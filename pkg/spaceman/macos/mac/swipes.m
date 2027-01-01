/* Trackpad gesture/pointer event tap and synchronous `ScrollSuppressor` C mirror.
 *
 * Ports oracle `src/macos/swipes.rs` and mirrors `pkg/spaceman/input/suppress.blood`.
 *
 * CRITICAL (#951): `NSEventTypeGesture` and mouse-button events are observed strictly
 * through a `kCGEventTapOptionListenOnly` tap on `CFRunLoopGetMain()`
 * (`kCFRunLoopCommonModes`). An active tap on gesture events leaves the Touch Bar
 * unresponsive to touch. `kCGEventScrollWheel` is placed in a separate
 * `kCGEventTapOptionDefault` (active) tap ONLY when `suppress_scroll` is enabled.
 *
 * Workspace swipe recognition (`Swipe.Tracker` / `SwipeGate`) remains in Blood; this
 * file emits raw `SM_EVENT_TOUCH_REPORT` records and keeps a synchronous C mirror of
 * `ScrollSuppressor` solely so `ScrollWheel` callbacks can drop swipe-owned scroll and
 * bounded post-lift momentum without a one-frame race.
 *
 * Parity contract: `pkg/spaceman/input/suppress.blood` is the declared pure-Blood
 * reference spec, and `pkg/spaceman/macos/native_tests.blood` differentially checks
 * this live C copy against it. The C copy exists because `CGEventTap` callbacks must
 * decide synchronously on the tap thread; Blood v0.0.27 `@c_fn`/`@export` cannot hold
 * mutable Blood state without `std.Unsafe` or accept `Vec`/`str` directly (see
 * `docs/blood-gaps.md`).
 */
#include "internal.h"
#include "spaceman_mac_test.h"

#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>

/* Constants matching `pkg/spaceman/input/{swipe,scrub,suppress}.blood` and `swipe_gate.blood`. */
#define SM_SCROLL_LOCK_DISTANCE             0.01
#define SM_SCROLL_MOMENTUM_DEADLINE_SECONDS 0.6
#define SM_SCROLL_POST_LIFT_TAIL_SECONDS    0.05
#define SM_SCROLL_PEEL_MAX_SECONDS          0.15
#define SM_SWIPE_STALE_SECONDS              0.5
#define SM_SCRUB_ENGAGE_DISTANCE            0.015
#define SM_SCRUB_HOLD_STALE_SECONDS         4.0
#define SM_SWIPE_PARTIAL_HOLD_SECONDS       0.15
#define SM_SWIPE_MAX_FINGERS                4u
#define SM_SWIPE_DOMINANCE                  2.0
#define SM_SPACE_SLIDE_DISTANCE             0.015
#define SM_SPACE_GESTURE_REFRESH_SECONDS    0.5
#define SM_NATURAL_SCROLL_TTL_NS            1000000000ull

/* Raw `CGScrollPhase` values matching `ScrollPhase.from_raw`. */
#define SM_SCROLL_PHASE_NONE      0u
#define SM_SCROLL_PHASE_BEGAN     1u
#define SM_SCROLL_PHASE_CHANGED   2u
#define SM_SCROLL_PHASE_ENDED     4u
#define SM_SCROLL_PHASE_CANCELLED 8u
#define SM_SCROLL_PHASE_MAY_BEGIN 128u

/* Raw `CGMomentumScrollPhase` values matching `MomentumPhase.from_raw`. */
#define SM_MOMENTUM_NONE     0u
#define SM_MOMENTUM_BEGIN    1u
#define SM_MOMENTUM_CONTINUE 2u
#define SM_MOMENTUM_END      3u

typedef struct SmTouchPt {
    double x;
    double y;
} SmTouchPt;

typedef struct SmScrollEvent {
    bool is_continuous;
    uint32_t phase;
    uint32_t momentum;
    double delta_x;
    double delta_y;
} SmScrollEvent;

/* ========================================================================= */
/* 1. Pure `ScrollSuppressor` C mirror (`pkg/spaceman/input/suppress.blood`) */
/* ========================================================================= */

typedef enum SmTouchStateKind {
    SM_TOUCH_IDLE = 0,
    SM_TOUCH_ACTIVE = 1,
    SM_TOUCH_SPENT = 2,
} SmTouchStateKind;

typedef struct SmActiveTouch {
    double start_x;
    double start_y;
    double last_at;
    bool horizontal;
    bool vertical;
    bool fired;
    bool has_peeling_since;
    double peeling_since;
    bool saw_scroll_began;
} SmActiveTouch;

typedef struct SmScrollSuppressor {
    uint8_t fingers; /* 3 or 4 */
    SmTouchStateKind kind;
    SmActiveTouch active;
    double spent_last_at;
    bool scrub_hold;
    bool has_momentum;
    double momentum_lifted_at;
    double momentum_deadline;
    bool unclosed_scroll_began;
    uint64_t reset_gen;
} SmScrollSuppressor;

static inline uint8_t sm_fingers_of(size_t count) {
    if (count == 3u) {
        return 3u;
    }
    if (count == 4u) {
        return 4u;
    }
    return 0u;
}

static SmTouchPt sm_swipe_centroid(const SmTouchPt *touches, size_t count) {
    double sum_x = 0.0;
    double sum_y = 0.0;
    for (size_t i = 0; i < count; i++) {
        sum_x += touches[i].x;
        sum_y += touches[i].y;
    }
    double denom = (double)count;
    return (SmTouchPt){ .x = sum_x / denom, .y = sum_y / denom };
}

static void sm_suppress_init(SmScrollSuppressor *s, uint8_t fingers) {
    memset(s, 0, sizeof(*s));
    s->fingers = (fingers == 4u) ? 4u : 3u;
    s->kind = SM_TOUCH_IDLE;
}

static void sm_suppress_reset(SmScrollSuppressor *s) {
    s->kind = SM_TOUCH_IDLE;
    memset(&s->active, 0, sizeof(s->active));
    s->spent_last_at = 0.0;
    s->scrub_hold = false;
    s->has_momentum = false;
    s->momentum_lifted_at = 0.0;
    s->momentum_deadline = 0.0;
    s->unclosed_scroll_began = false;
    s->reset_gen += 1ull;
}

static void sm_suppress_set_fingers(SmScrollSuppressor *s, uint8_t fingers) {
    uint8_t normalized = (fingers == 4u) ? 4u : 3u;
    if (s->fingers != normalized) {
        s->fingers = normalized;
        sm_suppress_reset(s);
    }
}

static void sm_suppress_set_scrub_hold(SmScrollSuppressor *s, bool enabled) {
    s->scrub_hold = enabled;
}

static double sm_suppress_active_stale_seconds(const SmScrollSuppressor *s) {
    return s->scrub_hold ? SM_SCRUB_HOLD_STALE_SECONDS : SM_SWIPE_STALE_SECONDS;
}

static bool sm_suppress_is_armed(const SmScrollSuppressor *s) {
    return s->kind == SM_TOUCH_ACTIVE || s->has_momentum;
}

static void sm_suppress_pointer_pressed(SmScrollSuppressor *s) {
    sm_suppress_reset(s);
}

static void sm_suppress_note_raw_report(
    SmScrollSuppressor *s,
    size_t count,
    size_t began,
    bool all_new
) {
    if (count >= 2u && (began == count || all_new) && sm_fingers_of(count) != s->fingers) {
        sm_suppress_reset(s);
    }
}

static void sm_suppress_hold(SmScrollSuppressor *s, double at) {
    double active_limit = sm_suppress_active_stale_seconds(s);
    if (s->kind == SM_TOUCH_ACTIVE) {
        if (at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->active.last_at
            && at - s->active.last_at <= active_limit) {
            s->active.last_at = fmax(s->active.last_at, at);
        } else {
            sm_suppress_reset(s);
        }
    } else if (s->kind == SM_TOUCH_SPENT) {
        if (at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->spent_last_at
            && at - s->spent_last_at <= SM_SWIPE_STALE_SECONDS) {
            s->spent_last_at = fmax(s->spent_last_at, at);
        } else {
            sm_suppress_reset(s);
        }
    }
}

static void sm_suppress_expire_stale(SmScrollSuppressor *s, double at) {
    double active_limit = sm_suppress_active_stale_seconds(s);
    if (s->kind == SM_TOUCH_ACTIVE) {
        bool fresh = (at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->active.last_at)
            && (at - s->active.last_at <= active_limit);
        bool peel_expired = s->active.has_peeling_since
            && (at - s->active.peeling_since > SM_SCROLL_PEEL_MAX_SECONDS);
        if (!fresh || peel_expired) {
            s->kind = SM_TOUCH_IDLE;
            s->scrub_hold = false;
            s->unclosed_scroll_began = false;
            if (peel_expired) {
                s->has_momentum = false;
            }
        }
    } else if (s->kind == SM_TOUCH_SPENT) {
        if (!(at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->spent_last_at
              && at - s->spent_last_at <= SM_SWIPE_STALE_SECONDS)) {
            s->kind = SM_TOUCH_IDLE;
        }
    }

    if (s->has_momentum) {
        if (!(at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->momentum_lifted_at
              && at <= s->momentum_deadline)) {
            s->has_momentum = false;
            if (s->kind == SM_TOUCH_IDLE) {
                s->unclosed_scroll_began = false;
            }
        }
    }
}

static void sm_suppress_advance_peel(SmScrollSuppressor *s, double at) {
    s->active.last_at = fmax(s->active.last_at, at);
    double since = at;
    if (s->active.has_peeling_since) {
        since = s->active.peeling_since;
    } else {
        s->active.has_peeling_since = true;
        s->active.peeling_since = at;
    }
    if (at - since > SM_SCROLL_PEEL_MAX_SECONDS) {
        sm_suppress_reset(s);
    }
}

static void sm_suppress_note_scrub_committed(
    SmScrollSuppressor *s,
    double at,
    const SmTouchPt *touches,
    size_t count
) {
    s->scrub_hold = false;
    if (count == 0u || touches == NULL) {
        s->kind = SM_TOUCH_IDLE;
        s->has_momentum = true;
        s->momentum_lifted_at = at;
        s->momentum_deadline = at + SM_SCROLL_MOMENTUM_DEADLINE_SECONDS;
    } else {
        SmTouchPt c = sm_swipe_centroid(touches, count);
        s->kind = SM_TOUCH_ACTIVE;
        s->active = (SmActiveTouch){
            .start_x = c.x,
            .start_y = c.y,
            .last_at = at,
            .horizontal = true,
            .vertical = false,
            .fired = true,
            .has_peeling_since = true,
            .peeling_since = at,
            .saw_scroll_began = false,
        };
    }
}

static void sm_suppress_on_frame(
    SmScrollSuppressor *s,
    double at,
    const SmTouchPt *touches,
    size_t count,
    bool swipe_fired
) {
    sm_suppress_expire_stale(s, at);

    if (count == 0u) {
        if (s->kind == SM_TOUCH_ACTIVE && s->active.fired) {
            s->has_momentum = true;
            s->momentum_lifted_at = at;
            s->momentum_deadline = at + SM_SCROLL_MOMENTUM_DEADLINE_SECONDS;
        } else {
            s->unclosed_scroll_began = false;
        }
        s->kind = SM_TOUCH_IDLE;
        s->scrub_hold = false;
        return;
    }

    if (count > SM_SWIPE_MAX_FINGERS) {
        if (s->kind == SM_TOUCH_ACTIVE && s->active.fired) {
            sm_suppress_advance_peel(s, at);
        } else {
            s->kind = SM_TOUCH_SPENT;
            s->spent_last_at = at;
            s->has_momentum = false;
            s->unclosed_scroll_began = false;
        }
        return;
    }

    uint8_t fingers = sm_fingers_of(count);
    if (fingers == 0u) {
        if (s->kind == SM_TOUCH_ACTIVE && s->active.fired) {
            sm_suppress_advance_peel(s, at);
        } else {
            s->kind = SM_TOUCH_IDLE;
            s->unclosed_scroll_began = false;
            if (count >= 2u) {
                s->has_momentum = false;
            }
        }
        return;
    }

    if (s->kind == SM_TOUCH_SPENT) {
        s->spent_last_at = fmax(s->spent_last_at, at);
        return;
    }

    if (s->kind == SM_TOUCH_ACTIVE && s->active.fired) {
        if (fingers == s->fingers) {
            s->active.last_at = fmax(s->active.last_at, at);
            s->active.has_peeling_since = false;
        } else {
            sm_suppress_advance_peel(s, at);
        }
        return;
    }

    if (fingers != s->fingers) {
        s->has_momentum = false;
        s->unclosed_scroll_began = false;
        if ((s->fingers == 3u && fingers == 4u)
            || (s->fingers == 4u && fingers == 3u && s->kind == SM_TOUCH_ACTIVE)) {
            s->kind = SM_TOUCH_SPENT;
            s->spent_last_at = at;
        } else {
            s->kind = SM_TOUCH_IDLE;
        }
        return;
    }

    SmTouchPt c = sm_swipe_centroid(touches, count);
    if (s->kind == SM_TOUCH_ACTIVE) {
        s->active.last_at = fmax(s->active.last_at, at);
        s->active.has_peeling_since = false;
        double dx = fabs(c.x - s->active.start_x);
        double dy = fabs(c.y - s->active.start_y);
        s->active.fired = s->active.fired || swipe_fired;
        s->active.horizontal = s->active.fired
            || (dx >= SM_SCROLL_LOCK_DISTANCE && dx >= SM_SWIPE_DOMINANCE * dy);
        s->active.vertical = !s->active.fired
            && dy >= SM_SCROLL_LOCK_DISTANCE
            && dy > dx;
    } else {
        s->unclosed_scroll_began = false;
        s->kind = SM_TOUCH_ACTIVE;
        s->active = (SmActiveTouch){
            .start_x = c.x,
            .start_y = c.y,
            .last_at = at,
            .horizontal = swipe_fired,
            .vertical = false,
            .fired = swipe_fired,
            .has_peeling_since = false,
            .peeling_since = 0.0,
            .saw_scroll_began = false,
        };
    }
}

static bool sm_suppress_should_suppress_scroll(
    SmScrollSuppressor *s,
    double at,
    SmScrollEvent ev
) {
    if (!sm_suppress_is_armed(s) || !ev.is_continuous) {
        return false;
    }
    sm_suppress_expire_stale(s, at);

    if (ev.momentum != SM_MOMENTUM_NONE) {
        if (s->has_momentum) {
            if (ev.momentum == SM_MOMENTUM_END) {
                s->has_momentum = false;
                if (s->kind == SM_TOUCH_IDLE) {
                    s->unclosed_scroll_began = false;
                }
            }
            return true;
        }
        if (s->kind == SM_TOUCH_ACTIVE) {
            bool was_fired = s->active.fired;
            s->kind = SM_TOUCH_IDLE;
            if (was_fired) {
                if (ev.momentum == SM_MOMENTUM_END) {
                    s->unclosed_scroll_began = false;
                } else {
                    s->has_momentum = true;
                    s->momentum_lifted_at = at;
                    s->momentum_deadline = at + SM_SCROLL_MOMENTUM_DEADLINE_SECONDS;
                }
                return true;
            }
            s->unclosed_scroll_began = false;
        }
        return false;
    }

    if (s->kind == SM_TOUCH_ACTIVE) {
        if (ev.phase != SM_SCROLL_PHASE_NONE && ev.phase != SM_SCROLL_PHASE_MAY_BEGIN) {
            s->has_momentum = false;
        }
        if ((ev.phase == SM_SCROLL_PHASE_MAY_BEGIN || ev.phase == SM_SCROLL_PHASE_BEGAN)
            && (s->active.has_peeling_since || s->active.saw_scroll_began)) {
            sm_suppress_reset(s);
            return false;
        }
        double adx = fabs(ev.delta_x);
        double ady = fabs(ev.delta_y);
        bool pre_lock_horizontal = !s->active.vertical
            && adx > 0.0
            && adx >= SM_SWIPE_DOMINANCE * ady;
        if (ev.phase == SM_SCROLL_PHASE_BEGAN) {
            s->active.saw_scroll_began = true;
            if (s->active.fired && !pre_lock_horizontal) {
                sm_suppress_reset(s);
                return false;
            }
        }
        if (!s->active.vertical && ev.phase == SM_SCROLL_PHASE_MAY_BEGIN) {
            return true;
        }
        bool is_end = (ev.phase == SM_SCROLL_PHASE_ENDED || ev.phase == SM_SCROLL_PHASE_CANCELLED);
        if (s->unclosed_scroll_began && is_end && ev.delta_x == 0.0 && ev.delta_y == 0.0) {
            if (!s->active.has_peeling_since) {
                s->active.has_peeling_since = true;
                s->active.peeling_since = at;
            }
            s->unclosed_scroll_began = false;
            return false;
        }
        if (s->active.fired || s->active.horizontal || pre_lock_horizontal) {
            if (is_end && !s->active.has_peeling_since) {
                s->active.has_peeling_since = true;
                s->active.peeling_since = at;
            }
            return true;
        }
        if (ev.phase == SM_SCROLL_PHASE_BEGAN) {
            s->unclosed_scroll_began = true;
        } else if (is_end) {
            s->unclosed_scroll_began = false;
        }
        return false;
    }

    if (s->has_momentum) {
        if (ev.phase == SM_SCROLL_PHASE_MAY_BEGIN || ev.phase == SM_SCROLL_PHASE_BEGAN) {
            s->has_momentum = false;
            s->unclosed_scroll_began = false;
            return false;
        }
        if (ev.phase == SM_SCROLL_PHASE_ENDED || ev.phase == SM_SCROLL_PHASE_CANCELLED) {
            if (s->unclosed_scroll_began && ev.delta_x == 0.0 && ev.delta_y == 0.0) {
                s->unclosed_scroll_began = false;
                return false;
            }
            return true;
        }
        if (ev.phase == SM_SCROLL_PHASE_CHANGED
            && at <= s->momentum_lifted_at + SM_SCROLL_POST_LIFT_TAIL_SECONDS) {
            return true;
        }
        s->has_momentum = false;
        s->unclosed_scroll_began = false;
        return false;
    }

    return false;
}

/* Trace payload schema (little-endian, no SMW1 header):
 *   u8 initial_fingers (3 or 4), u32 op_count, then `op_count` ops:
 *     0: reset
 *     1: pointer_pressed
 *     2: set_fingers(u8 fingers)
 *     3: set_scrub_hold(u8 enabled)
 *     4: note_raw_report(u8 count, u8 began, u8 all_new)
 *     5: hold(f64 at)
 *     6: note_scrub_committed(f64 at, u8 count <= 16, { f64 x, f64 y }[count])
 *     7: on_frame(f64 at, u8 fired, u8 count <= 16, { f64 x, f64 y }[count])
 *     8: should_suppress_scroll(f64 at, u8 is_continuous, u32 phase, u32 momentum,
 *                               f64 delta_x, f64 delta_y) -> writes 0/1 to `out`
 *     9: is_armed -> writes 0/1 to `out`
 * Returns number of bytes written to `out` (>= 0), or negative `SM_ERR_*`. */
SM_TEST_HOOK int32_t spaceman_mac_test_suppress_scroll(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap
) {
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint8_t initial_fingers = 0;
    uint32_t op_count = 0;
    if (!sm_read_u8(&r, &initial_fingers) || !sm_read_u32(&r, &op_count)) {
        return SM_ERR_INVALID;
    }
    if (initial_fingers != 3u && initial_fingers != 4u) {
        return SM_ERR_INVALID;
    }
    if (op_count > sm_reader_remaining(&r)) {
        return SM_ERR_INVALID;
    }

    SmScrollSuppressor s;
    sm_suppress_init(&s, initial_fingers);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0;

    for (uint32_t i = 0; i < op_count; i++) {
        uint8_t tag = 0;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_suppress_reset(&s);
                break;
            case 1u:
                sm_suppress_pointer_pressed(&s);
                break;
            case 2u: {
                uint8_t fingers = 0;
                if (!sm_read_u8(&r, &fingers) || (fingers != 3u && fingers != 4u)) {
                    return SM_ERR_INVALID;
                }
                sm_suppress_set_fingers(&s, fingers);
                break;
            }
            case 3u: {
                uint8_t enabled = 0;
                if (!sm_read_u8(&r, &enabled)) {
                    return SM_ERR_INVALID;
                }
                sm_suppress_set_scrub_hold(&s, enabled != 0);
                break;
            }
            case 4u: {
                uint8_t count = 0;
                uint8_t began = 0;
                uint8_t all_new = 0;
                if (!sm_read_u8(&r, &count)
                    || !sm_read_u8(&r, &began)
                    || !sm_read_u8(&r, &all_new)) {
                    return SM_ERR_INVALID;
                }
                sm_suppress_note_raw_report(&s, (size_t)count, (size_t)began, all_new != 0);
                break;
            }
            case 5u: {
                double at = 0.0;
                if (!sm_read_f64(&r, &at)) {
                    return SM_ERR_INVALID;
                }
                sm_suppress_hold(&s, at);
                break;
            }
            case 6u: {
                double at = 0.0;
                uint8_t count = 0;
                if (!sm_read_f64(&r, &at) || !sm_read_u8(&r, &count)
                    || count > SM_TOUCH_MAX_CONTACTS) {
                    return SM_ERR_INVALID;
                }
                for (uint8_t k = 0; k < count; k++) {
                    if (!sm_read_f64(&r, &pts[k].x) || !sm_read_f64(&r, &pts[k].y)) {
                        return SM_ERR_INVALID;
                    }
                }
                sm_suppress_note_scrub_committed(&s, at, pts, (size_t)count);
                break;
            }
            case 7u: {
                double at = 0.0;
                uint8_t fired = 0;
                uint8_t count = 0;
                if (!sm_read_f64(&r, &at)
                    || !sm_read_u8(&r, &fired)
                    || !sm_read_u8(&r, &count)
                    || count > SM_TOUCH_MAX_CONTACTS) {
                    return SM_ERR_INVALID;
                }
                for (uint8_t k = 0; k < count; k++) {
                    if (!sm_read_f64(&r, &pts[k].x) || !sm_read_f64(&r, &pts[k].y)) {
                        return SM_ERR_INVALID;
                    }
                }
                sm_suppress_on_frame(&s, at, pts, (size_t)count, fired != 0);
                break;
            }
            case 8u: {
                double at = 0.0;
                uint8_t is_cont = 0;
                SmScrollEvent ev;
                memset(&ev, 0, sizeof(ev));
                if (!sm_read_f64(&r, &at)
                    || !sm_read_u8(&r, &is_cont)
                    || !sm_read_u32(&r, &ev.phase)
                    || !sm_read_u32(&r, &ev.momentum)
                    || !sm_read_f64(&r, &ev.delta_x)
                    || !sm_read_f64(&r, &ev.delta_y)) {
                    return SM_ERR_INVALID;
                }
                ev.is_continuous = (is_cont != 0);
                if (written >= out_cap || out == NULL) {
                    return SM_ERR_BUFFER_TOO_SMALL;
                }
                if (written >= (uint64_t)INT32_MAX) {
                    return SM_ERR_INVALID;
                }
                out[written++] = sm_suppress_should_suppress_scroll(&s, at, ev) ? 1u : 0u;
                break;
            }
            case 9u: {
                if (written >= out_cap || out == NULL) {
                    return SM_ERR_BUFFER_TOO_SMALL;
                }
                if (written >= (uint64_t)INT32_MAX) {
                    return SM_ERR_INVALID;
                }
                out[written++] = sm_suppress_is_armed(&s) ? 1u : 0u;
                break;
            }
            default:
                return SM_ERR_INVALID;
        }
    }

    if (sm_reader_remaining(&r) != 0) {
        return SM_ERR_INVALID;
    }
    return (int32_t)written;
}

/* ========================================================================= */
/* 2. Minimal live TouchFilter + fire-bit mirror (feeds C ScrollSuppressor)  */
/* ========================================================================= */

typedef struct SmTouchFilter {
    size_t count;
    size_t id_count;
    uint64_t ids[SM_TOUCH_MAX_CONTACTS];
    bool has_last_report;
    double last_report;
    bool has_short_since;
    double short_since;
} SmTouchFilter;

static void sm_filter_reset(SmTouchFilter *f) {
    memset(f, 0, sizeof(*f));
}

static bool sm_filter_are_all_new(const SmTouchFilter *f, const uint64_t *ids, size_t id_count) {
    if (id_count == 0u || f->id_count == 0u) {
        return false;
    }
    for (size_t i = 0; i < id_count; i++) {
        for (size_t j = 0; j < f->id_count; j++) {
            if (f->ids[j] == ids[i]) {
                return false;
            }
        }
    }
    return true;
}

/* Returns true if the report is accepted; sets `*out_restart` on a fresh replacement set. */
static bool sm_filter_accept(
    SmTouchFilter *f,
    double at,
    size_t count,
    size_t began,
    bool lifted,
    const uint64_t *ids,
    size_t id_count,
    double stale_limit,
    bool *out_restart
) {
    *out_restart = false;
    if (f->has_last_report && at - f->last_report > stale_limit) {
        f->count = 0u;
        f->id_count = 0u;
        f->has_short_since = false;
    }
    f->has_last_report = true;
    f->last_report = at;

    size_t clamped_ids = id_count > SM_TOUCH_MAX_CONTACTS ? SM_TOUCH_MAX_CONTACTS : id_count;
    size_t min_set = f->count < 3u ? f->count : 3u;
    bool whole_set = (count > 0u && count >= min_set);
    bool all_new = sm_filter_are_all_new(f, ids, clamped_ids);
    bool restart = (f->count > 0u && whole_set && (began == count || all_new));
    if (!(restart || lifted || count >= f->count)) {
        if (!f->has_short_since) {
            f->has_short_since = true;
            f->short_since = at;
        }
        if (at - f->short_since < SM_SWIPE_PARTIAL_HOLD_SECONDS) {
            return false;
        }
    }
    f->count = count;
    f->id_count = clamped_ids;
    for (size_t i = 0; i < clamped_ids; i++) {
        f->ids[i] = ids[i];
    }
    f->has_short_since = false;
    *out_restart = restart;
    return true;
}

typedef enum SmFireState {
    SM_FIRE_READY = 0,
    SM_FIRE_TRACKING = 1,
    SM_FIRE_SPENT = 2,
} SmFireState;

typedef struct SmFireTracker {
    SmFireState state;
    uint8_t fingers;
    double start_x;
    double start_y;
    bool has_last;
    double last_at;
    double threshold;
} SmFireTracker;

static void sm_fire_reset(SmFireTracker *t) {
    t->state = SM_FIRE_READY;
    t->fingers = 0u;
    t->start_x = 0.0;
    t->start_y = 0.0;
    t->has_last = false;
    t->last_at = 0.0;
}

/* Returns the finger count (3 or 4) that just crossed `threshold`, else 0. */
static uint8_t sm_fire_frame(SmFireTracker *t, double at, const SmTouchPt *pts, size_t count) {
    if (t->has_last && at - t->last_at > SM_SWIPE_STALE_SECONDS) {
        t->state = SM_FIRE_READY;
    }
    t->has_last = true;
    t->last_at = at;
    if (count == 0u) {
        t->state = SM_FIRE_READY;
        return 0u;
    }
    if (count > SM_SWIPE_MAX_FINGERS) {
        t->state = SM_FIRE_SPENT;
        return 0u;
    }
    if (t->state == SM_FIRE_SPENT) {
        return 0u;
    }
    uint8_t fingers = sm_fingers_of(count);
    if (fingers == 0u) {
        t->state = SM_FIRE_READY;
        return 0u;
    }
    SmTouchPt c = sm_swipe_centroid(pts, count);
    if (t->state == SM_FIRE_TRACKING && t->fingers == fingers) {
        double dx = fabs(c.x - t->start_x);
        double dy = fabs(c.y - t->start_y);
        if (dx < t->threshold || dx < SM_SWIPE_DOMINANCE * dy) {
            return 0u;
        }
        t->state = SM_FIRE_SPENT;
        return fingers;
    }
    if (t->state == SM_FIRE_TRACKING && t->fingers == 4u) {
        t->state = SM_FIRE_SPENT;
        return 0u;
    }
    t->state = SM_FIRE_TRACKING;
    t->fingers = fingers;
    t->start_x = c.x;
    t->start_y = c.y;
    return 0u;
}

/* Synchronous `SpaceSlide` mirror (`pkg/spaceman/input/swipe.blood`) so horizontal
 * 3/4-finger macOS Space slides publish `space_gesture_at` immediately inside the
 * `kCFRunLoopCommonModes` tap callback (including while menus track). */
typedef struct SmSpaceSlide {
    bool has_anchor;
    size_t count;
    double start_x;
    double start_y;
} SmSpaceSlide;

static void sm_space_slide_reset(SmSpaceSlide *s) {
    s->has_anchor = false;
    s->count = 0u;
    s->start_x = 0.0;
    s->start_y = 0.0;
}

static bool sm_space_slide_frame(SmSpaceSlide *s, const SmTouchPt *pts, size_t count) {
    if (count != 3u && count != 4u) {
        sm_space_slide_reset(s);
        return false;
    }
    SmTouchPt c = sm_swipe_centroid(pts, count);
    if (s->has_anchor && s->count == count) {
        double dx = fabs(c.x - s->start_x);
        double dy = fabs(c.y - s->start_y);
        return dx >= SM_SPACE_SLIDE_DISTANCE && dx > dy;
    }
    s->has_anchor = true;
    s->count = count;
    s->start_x = c.x;
    s->start_y = c.y;
    return false;
}

/* ========================================================================= */
/* 3. Live CGEventTap state (main thread only)                               */
/* ========================================================================= */

typedef enum SmScrubState {
    SM_SCRUB_READY = 0,
    SM_SCRUB_PENDING = 1,
    SM_SCRUB_ACTIVE = 2,
    SM_SCRUB_SPENT = 3,
} SmScrubState;

/* Lightweight synchronous mirror of `ScrubTracker` engagement/release/cancel state
 * (continuous progress and target offset stay in Blood's `SwipeGate`). */
typedef struct SmScrubTracker {
    SmScrubState state;
    double start_x;
    double start_y;
    bool has_last;
    double last_at;
} SmScrubTracker;

static void sm_scrub_reset(SmScrubTracker *t) {
    t->state = SM_SCRUB_READY;
    t->start_x = 0.0;
    t->start_y = 0.0;
    t->has_last = false;
    t->last_at = 0.0;
}

static void sm_scrub_cancel(SmScrubTracker *t) {
    t->state = (t->state == SM_SCRUB_ACTIVE) ? SM_SCRUB_SPENT : SM_SCRUB_READY;
}

/* Returns true if a horizontal scrub is actively engaged after this frame. */
static bool sm_scrub_frame(
    SmScrubTracker *t,
    uint8_t expected_fingers,
    double at,
    const SmTouchPt *pts,
    size_t count,
    bool lifted,
    bool *out_released,
    bool *out_cancelled
) {
    *out_released = false;
    *out_cancelled = false;
    bool stale_short = false;
    bool stale_scrub = false;
    if (t->has_last) {
        double dt = at - t->last_at;
        stale_short = !(dt >= 0.0 && dt <= SM_SWIPE_STALE_SECONDS);
        stale_scrub = !(dt >= 0.0 && dt <= SM_SCRUB_HOLD_STALE_SECONDS);
    }
    t->has_last = true;
    t->last_at = at;

    if (t->state == SM_SCRUB_ACTIVE) {
        if (stale_scrub) {
            t->state = SM_SCRUB_READY;
            *out_cancelled = true;
            return false;
        }
        if (count == 0u || pts == NULL) {
            t->state = SM_SCRUB_READY;
            *out_released = true;
            return false;
        }
        size_t expected = (size_t)expected_fingers;
        if (count < expected) {
            t->state = SM_SCRUB_SPENT;
            if (lifted || !stale_short) {
                *out_released = true;
            } else {
                *out_cancelled = true;
            }
            return false;
        }
        if (count > expected) {
            t->state = SM_SCRUB_SPENT;
            *out_cancelled = true;
            return false;
        }
        return true;
    }

    if (stale_short) {
        t->state = SM_SCRUB_READY;
    }
    if (count == 0u || pts == NULL) {
        t->state = SM_SCRUB_READY;
        return false;
    }
    if (count > SM_SWIPE_MAX_FINGERS) {
        t->state = SM_SCRUB_SPENT;
        return false;
    }
    if (t->state == SM_SCRUB_SPENT) {
        return false;
    }
    uint8_t fingers = sm_fingers_of(count);
    if (fingers == 0u) {
        t->state = SM_SCRUB_READY;
        return false;
    }
    if (fingers != expected_fingers) {
        if ((expected_fingers == 3u && fingers == 4u)
            || (expected_fingers == 4u && fingers == 3u && t->state == SM_SCRUB_PENDING)) {
            t->state = SM_SCRUB_SPENT;
        } else {
            t->state = SM_SCRUB_READY;
        }
        return false;
    }

    SmTouchPt c = sm_swipe_centroid(pts, count);
    if (t->state != SM_SCRUB_PENDING) {
        t->state = SM_SCRUB_PENDING;
        t->start_x = c.x;
        t->start_y = c.y;
        return false;
    }
    double dx = fabs(c.x - t->start_x);
    double dy = fabs(c.y - t->start_y);
    if (dy >= SM_SCRUB_ENGAGE_DISTANCE && dy > dx) {
        t->state = SM_SCRUB_SPENT;
        return false;
    }
    if (dx < SM_SCRUB_ENGAGE_DISTANCE || dx < SM_SWIPE_DOMINANCE * dy) {
        return false;
    }
    t->state = SM_SCRUB_ACTIVE;
    return true;
}

typedef struct SmSwipeMonitor {
    bool active;
    bool suppress_scroll;
    bool scrub_mode;
    bool left_button_down;
    bool forwarded_left_down;
    bool forwarded_touch_seq;
    bool touching;
    bool suppressed;
    bool sliding_spaces;
    bool has_last_frame;
    double last_frame;
    bool has_last_scroll_reset;
    double last_scroll_reset_at;
    uint64_t last_seen_reset_gen;
    bool has_last_scrub_commit;
    double last_scrub_commit_at;
    bool has_last_space_note;
    double last_space_note;
    bool space_gesture_note_due;
    SmTouchPt last_touches[SM_TOUCH_MAX_CONTACTS];
    size_t last_touch_count;
    SmTouchFilter filter;
    SmFireTracker fire;
    SmScrubTracker scrub;
    SmSpaceSlide space_slide;
    SmScrollSuppressor scroll;
    CFMachPortRef listen_tap;
    CFRunLoopSourceRef listen_source;
    CFMachPortRef scroll_tap;
    CFRunLoopSourceRef scroll_source;
} SmSwipeMonitor;

static SmSwipeMonitor g_swipe;

static inline double sm_swipe_stale_limit(void) {
    return (g_swipe.scrub_mode && g_swipe.scrub.state == SM_SCRUB_ACTIVE)
        ? SM_SCRUB_HOLD_STALE_SECONDS
        : SM_SWIPE_STALE_SECONDS;
}

static void sm_swipe_record_scroll_reset(double at) {
    double stamp = at;
    if (g_swipe.has_last_frame && g_swipe.last_frame > stamp) {
        stamp = g_swipe.last_frame;
    }
    if (!g_swipe.has_last_scroll_reset || stamp > g_swipe.last_scroll_reset_at) {
        g_swipe.has_last_scroll_reset = true;
        g_swipe.last_scroll_reset_at = stamp;
    }
}

static void sm_swipe_sync_scroll_reset(double at) {
    if (g_swipe.scroll.reset_gen != g_swipe.last_seen_reset_gen) {
        g_swipe.last_seen_reset_gen = g_swipe.scroll.reset_gen;
        sm_swipe_record_scroll_reset(at);
    }
}

static void sm_swipe_record_scrub_commit(double at) {
    if (!g_swipe.has_last_scrub_commit || at > g_swipe.last_scrub_commit_at) {
        g_swipe.has_last_scrub_commit = true;
        g_swipe.last_scrub_commit_at = at;
    }
}

static void sm_swipe_reset_tracking(void) {
    if (g_swipe.has_last_frame) {
        sm_swipe_record_scroll_reset(g_swipe.last_frame);
    }
    g_swipe.left_button_down = false;
    g_swipe.forwarded_left_down = false;
    g_swipe.forwarded_touch_seq = false;
    g_swipe.touching = false;
    g_swipe.suppressed = false;
    g_swipe.sliding_spaces = false;
    g_swipe.has_last_frame = false;
    g_swipe.last_frame = 0.0;
    g_swipe.has_last_space_note = false;
    g_swipe.last_space_note = 0.0;
    g_swipe.space_gesture_note_due = false;
    g_swipe.last_touch_count = 0u;
    sm_filter_reset(&g_swipe.filter);
    sm_fire_reset(&g_swipe.fire);
    sm_scrub_reset(&g_swipe.scrub);
    sm_space_slide_reset(&g_swipe.space_slide);
    sm_suppress_reset(&g_swipe.scroll);
    g_swipe.last_seen_reset_gen = g_swipe.scroll.reset_gen;
}

static void sm_swipe_pointer_pressed(double at) {
    sm_suppress_pointer_pressed(&g_swipe.scroll);
    sm_swipe_sync_scroll_reset(at);
    if (g_swipe.touching) {
        g_swipe.suppressed = true;
        g_swipe.sliding_spaces = false;
        sm_space_slide_reset(&g_swipe.space_slide);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        g_swipe.space_gesture_note_due = false;
        sm_fire_reset(&g_swipe.fire);
        sm_scrub_cancel(&g_swipe.scrub);
    } else {
        sm_scrub_reset(&g_swipe.scrub);
    }
}

static void sm_swipe_feed_frame(
    double at,
    const SmTouchPt *pts,
    size_t count,
    bool pointer_down,
    bool lifted
) {
    double stale_limit = sm_swipe_stale_limit();
    if (g_swipe.has_last_frame
        && !(at >= g_swipe.last_frame && at - g_swipe.last_frame <= stale_limit)) {
        g_swipe.suppressed = false;
        g_swipe.touching = false;
        g_swipe.sliding_spaces = false;
        sm_space_slide_reset(&g_swipe.space_slide);
        sm_suppress_reset(&g_swipe.scroll);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        g_swipe.space_gesture_note_due = false;
    }
    g_swipe.has_last_frame = true;
    g_swipe.last_frame = at;

    if (count == 0u) {
        bool was_sliding = g_swipe.sliding_spaces;
        g_swipe.touching = false;
        g_swipe.suppressed = false;
        g_swipe.sliding_spaces = false;
        sm_space_slide_reset(&g_swipe.space_slide);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        if (was_sliding) {
            g_swipe.space_gesture_note_due = true;
        }
        g_swipe.last_touch_count = 0u;
        bool scrub_released = false;
        bool scrub_cancelled = false;
        if (g_swipe.scrub_mode) {
            (void)sm_scrub_frame(
                &g_swipe.scrub,
                g_swipe.scroll.fingers,
                at,
                NULL,
                0u,
                lifted,
                &scrub_released,
                &scrub_cancelled
            );
        } else {
            (void)sm_fire_frame(&g_swipe.fire, at, NULL, 0u);
        }
        sm_suppress_on_frame(&g_swipe.scroll, at, NULL, 0u, false);
        sm_suppress_set_scrub_hold(&g_swipe.scroll, false);
        if (scrub_released) {
            sm_suppress_note_scrub_committed(&g_swipe.scroll, at, NULL, 0u);
            sm_swipe_record_scrub_commit(at);
        }
        return;
    }

    g_swipe.touching = true;
    g_swipe.last_touch_count = count;
    memcpy(g_swipe.last_touches, pts, count * sizeof(SmTouchPt));

    if (pointer_down) {
        g_swipe.suppressed = true;
        g_swipe.sliding_spaces = false;
        sm_space_slide_reset(&g_swipe.space_slide);
        sm_suppress_pointer_pressed(&g_swipe.scroll);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        g_swipe.space_gesture_note_due = false;
        sm_fire_reset(&g_swipe.fire);
        sm_scrub_cancel(&g_swipe.scrub);
        return;
    }
    if (g_swipe.suppressed) {
        sm_suppress_pointer_pressed(&g_swipe.scroll);
        return;
    }
    bool recognized = false;
    bool emitted = false;
    bool scrub_released = false;
    bool scrub_cancelled = false;
    if (g_swipe.scrub_mode) {
        recognized = sm_scrub_frame(
            &g_swipe.scrub,
            g_swipe.scroll.fingers,
            at,
            pts,
            count,
            lifted,
            &scrub_released,
            &scrub_cancelled
        );
        emitted = recognized || scrub_released || scrub_cancelled;
    } else {
        uint8_t fired_fingers = sm_fire_frame(&g_swipe.fire, at, pts, count);
        recognized = (fired_fingers != 0u && fired_fingers == g_swipe.scroll.fingers);
        emitted = (fired_fingers != 0u);
    }
    sm_suppress_on_frame(&g_swipe.scroll, at, pts, count, recognized);
    sm_suppress_set_scrub_hold(&g_swipe.scroll, recognized);
    if (scrub_released) {
        sm_suppress_note_scrub_committed(&g_swipe.scroll, at, pts, count);
        sm_swipe_record_scrub_commit(at);
    } else if (g_swipe.scrub_mode && scrub_cancelled) {
        sm_suppress_reset(&g_swipe.scroll);
    }

    /* Tracked apart from the workspace swipe so macOS desktop slides stay covered (#677). */
    bool slid = sm_space_slide_frame(&g_swipe.space_slide, pts, count);
    if (!g_swipe.sliding_spaces && (emitted || slid)) {
        g_swipe.sliding_spaces = true;
        g_swipe.has_last_space_note = true;
        g_swipe.last_space_note = at;
        g_swipe.space_gesture_note_due = true;
    } else if (g_swipe.sliding_spaces
               && (!g_swipe.has_last_space_note
                   || at - g_swipe.last_space_note >= SM_SPACE_GESTURE_REFRESH_SECONDS)) {
        g_swipe.has_last_space_note = true;
        g_swipe.last_space_note = at;
        g_swipe.space_gesture_note_due = true;
    }
}

static bool sm_pointer_button_down(void) {
    return NSEvent.pressedMouseButtons != 0
        || CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)
        || CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft);
}

static _Atomic bool g_natural_scroll_dirty = true;
static bool g_natural_scroll_cached = true;
static uint64_t g_natural_scroll_checked_ns = 0ull;
static id g_natural_scroll_defaults_observer = nil;
static id g_natural_scroll_dist_observer = nil;

static bool sm_natural_scrolling(bool sequence_start) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_natural_scroll_defaults_observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSUserDefaultsDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            atomic_store_explicit(&g_natural_scroll_dirty, true, memory_order_release);
        }];
        g_natural_scroll_dist_observer = [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:@"SwipeScrollDirectionDidChangeNotification"
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            atomic_store_explicit(&g_natural_scroll_dirty, true, memory_order_release);
        }];
    });
    bool dirty = atomic_exchange_explicit(&g_natural_scroll_dirty, false, memory_order_acq_rel);
    uint64_t now_ns = spaceman_mac_now_ns();
    bool expired = g_natural_scroll_checked_ns == 0ull
        || (now_ns >= g_natural_scroll_checked_ns
            && now_ns - g_natural_scroll_checked_ns >= SM_NATURAL_SCROLL_TTL_NS);
    if (dirty || sequence_start || expired) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *key = @"com.apple.swipescrolldirection";
        g_natural_scroll_cached = ([defaults objectForKey:key] == nil)
            ? true
            : ([defaults boolForKey:key] != NO);
        g_natural_scroll_checked_ns = now_ns;
    }
    return g_natural_scroll_cached;
}

static inline void sm_write_u32_le(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xffu);
    dst[1] = (uint8_t)((v >> 8) & 0xffu);
    dst[2] = (uint8_t)((v >> 16) & 0xffu);
    dst[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline void sm_write_u64_le(uint8_t *dst, uint64_t v) {
    for (size_t i = 0; i < 8u; i++) {
        dst[i] = (uint8_t)((v >> (i * 8u)) & 0xffu);
    }
}

static inline void sm_write_f64_le(uint8_t *dst, double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_write_u64_le(dst, bits);
}

static inline void sm_write_i32_le(uint8_t *dst, int32_t v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    sm_write_u32_le(dst, bits);
}

static bool sm_push_touch_report(
    double at_sec,
    int32_t ptr_x,
    int32_t ptr_y,
    uint8_t flags,
    uint8_t began,
    uint8_t count,
    const SmTouchPt *pts,
    const uint64_t *ids,
    bool priority
) {
    /* 8 (at_sec) + 4 (x) + 4 (y) + 1 (flags) + 1 (began) + 1 (count) + 16 * 24 = 403 bytes. */
    uint8_t buf[19u + SM_TOUCH_MAX_CONTACTS * 24u];
    uint8_t n = count > SM_TOUCH_MAX_CONTACTS ? (uint8_t)SM_TOUCH_MAX_CONTACTS : count;
    size_t pos = 0;
    sm_write_f64_le(buf + pos, at_sec);
    pos += 8u;
    sm_write_i32_le(buf + pos, ptr_x);
    pos += 4u;
    sm_write_i32_le(buf + pos, ptr_y);
    pos += 4u;
    buf[pos++] = flags;
    buf[pos++] = began;
    buf[pos++] = n;
    for (uint8_t i = 0; i < n; i++) {
        sm_write_f64_le(buf + pos, pts[i].x);
        pos += 8u;
        sm_write_f64_le(buf + pos, pts[i].y);
        pos += 8u;
        sm_write_u64_le(buf + pos, ids != NULL ? ids[i] : 0ull);
        pos += 8u;
    }
    return sm_event_push(SM_EVENT_TOUCH_REPORT, 0, buf, (uint32_t)pos, priority);
}

static SmScrollEvent sm_scroll_event_from_cg(CGEventRef event) {
    bool is_cont = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous) != 0;
    int64_t raw_phase = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
    int64_t raw_mom = CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase);
    uint32_t phase = (raw_phase >= 0 && raw_phase <= (int64_t)UINT32_MAX)
        ? (uint32_t)raw_phase
        : 0u;
    uint32_t momentum = (raw_mom >= 0 && raw_mom <= (int64_t)UINT32_MAX)
        ? (uint32_t)raw_mom
        : 0u;
    double dx = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis2);
    double dy = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1);
    if (dx == 0.0 && dy == 0.0) {
        dx = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis2);
        dy = CGEventGetDoubleValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1);
    }
    return (SmScrollEvent){
        .is_continuous = is_cont,
        .phase = phase,
        .momentum = momentum,
        .delta_x = dx,
        .delta_y = dy,
    };
}

typedef struct {
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t ids[SM_TOUCH_MAX_CONTACTS];
    size_t count;
    size_t began;
    bool lifted;
    bool identified;
    bool saw_supported;
    bool saw_unsupported;
    bool threw;
} SmCollectedTouches;

/* Main-run-loop-only latches so an unexpected AppKit touch exception logs at most once per run. */
static bool g_swipe_logged_all_touches_throw = false;
static bool g_swipe_logged_position_throw = false;

/* Reads `touch.normalizedPosition` and rejects non-finite coordinates.
 * AppKit's `-[NSTouch normalizedPosition]` asserts on an internal coordinate-space flag rather
 * than reading `touch.type` directly, so a touch reporting `NSTouchTypeIndirect` (for example
 * over Universal Control) can still raise `NSInternalInconsistencyException` (#1072). Keep zero
 * ARC-managed locals inside `@try` because `package.blood` compiles with `-fobjc-arc` without
 * `-fobjc-arc-exceptions`. */
static bool sm_swipe_read_normalized_position(NSTouch *touch, NSPoint *out_pos, bool *out_threw) {
    if (touch == nil || out_pos == NULL) {
        return false;
    }
    NSPoint pos = NSZeroPoint;
    @try {
        pos = touch.normalizedPosition;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return false;
    }
    if (!isfinite((double)pos.x) || !isfinite((double)pos.y)) {
        return false;
    }
    *out_pos = pos;
    return true;
}

/* Reads `ns_event.allTouches`, skipping `NSEventTypeDirectTouch` and catching AppKit's assertion
 * if a converted gesture `CGEvent` maps to an `NSEventType` that does not carry touches. Sets
 * `*out_ok` to `false` when the caller should ignore the event without altering swipe state.
 * `touches` is declared outside `@try` (no ARC-managed locals or retained temporaries inside
 * `@try`, since `package.blood` compiles without `-fobjc-arc-exceptions`). */
static NSSet<NSTouch *> *sm_swipe_event_touches(
    NSEvent *ns_event,
    bool *out_ok,
    bool *out_threw
) {
    if (out_ok != NULL) {
        *out_ok = false;
    }
    if (ns_event == nil || ns_event.type == NSEventTypeDirectTouch) {
        return nil;
    }
    NSSet<NSTouch *> *touches = nil;
    @try {
        touches = ns_event.allTouches;
    } @catch (NSException *exception) {
        (void)exception;
        if (out_threw != NULL) {
            *out_threw = true;
        }
        return nil;
    }
    if (out_ok != NULL) {
        *out_ok = true;
    }
    return touches;
}

/* Collects indirect (trackpad) touches from `touches`. Skips non-indirect touches before reading
 * phase, position, or identity so they cannot raise `NSInternalInconsistencyException`, change
 * finger counts, or set `lifted` (#1072). Returns `false` when the set held only unsupported
 * touches so callers ignore the event instead of treating it as a finger lift; genuinely empty
 * sets still return `true` to preserve existing empty-frame handling. */
static bool sm_swipe_collect_touches(NSSet<NSTouch *> *touches, SmCollectedTouches *out) {
    if (out == NULL) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->identified = true;
    for (NSTouch *touch in touches) {
        if (touch.type != NSTouchTypeIndirect) {
            out->saw_unsupported = true;
            continue;
        }
        NSTouchPhase phase = touch.phase;
        if ((phase & (NSTouchPhaseEnded | NSTouchPhaseCancelled)) != 0) {
            out->lifted = true;
            out->saw_supported = true;
        } else if ((phase & NSTouchPhaseTouching) != 0) {
            if (out->count >= SM_TOUCH_MAX_CONTACTS) {
                out->saw_supported = true;
                continue;
            }
            NSPoint pos = NSZeroPoint;
            if (!sm_swipe_read_normalized_position(touch, &pos, &out->threw)) {
                out->saw_unsupported = true;
                continue;
            }
            out->saw_supported = true;
            if ((phase & NSTouchPhaseBegan) != 0) {
                out->began += 1u;
            }
            out->pts[out->count] = (SmTouchPt){ .x = (double)pos.x, .y = (double)pos.y };
            id<NSObject, NSCopying> identity = touch.identity;
            if (identity != nil && [(id)identity isKindOfClass:[NSObject class]]) {
                out->ids[out->count] = (uint64_t)[identity hash];
            } else {
                out->ids[out->count] = 0ull;
                out->identified = false;
            }
            out->count += 1u;
        } else {
            out->saw_supported = true;
        }
    }
    return !(out->saw_unsupported && !out->saw_supported);
}

static CGEventRef sm_swipe_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    (void)user_info;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (!g_swipe.active) {
            return event;
        }
        double at = event != NULL ? (double)CGEventGetTimestamp(event) * 1e-9 : 0.0;
        sm_swipe_reset_tracking();
        if (at > 0.0) {
            sm_swipe_record_scroll_reset(at);
        }
        if (g_swipe.listen_tap != NULL) {
            CGEventTapEnable(g_swipe.listen_tap, true);
        }
        if (g_swipe.scroll_tap != NULL) {
            CGEventTapEnable(g_swipe.scroll_tap, true);
        }
        if (!sm_push_touch_report(at, 0, 0, SM_TOUCH_FLAG_TAP_RESET, 0u, 0u, NULL, NULL, true)) {
            sm_sticky_set(SM_STICKY_SWIPE_TAP_DISABLED);
        }
        return event;
    }

    if (!g_swipe.active || event == NULL) {
        return event;
    }

    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseDragged) {
        bool was_left_down = g_swipe.left_button_down;
        bool was_unsuppressed_touch = g_swipe.touching && !g_swipe.suppressed;
        double at = (double)CGEventGetTimestamp(event) * 1e-9;
        g_swipe.left_button_down = true;
        sm_swipe_pointer_pressed(at);
        /* Avoid waking main on every 120+ Hz drag frame once left-button-down has already
         * been forwarded and no active forwarded touch sequence still needs suppressing. */
        if (type == kCGEventLeftMouseDown
            || !was_left_down
            || !g_swipe.forwarded_left_down
            || (g_swipe.forwarded_touch_seq && was_unsuppressed_touch)) {
            if (sm_push_touch_report(
                    at, 0, 0,
                    (uint8_t)(SM_TOUCH_FLAG_POINTER_PRESSED | SM_TOUCH_FLAG_BUTTON_DOWN),
                    0u, 0u, NULL, NULL, false)) {
                g_swipe.forwarded_left_down = true;
            }
        }
        return event;
    }
    if (type == kCGEventLeftMouseUp) {
        g_swipe.left_button_down = false;
        if (g_swipe.forwarded_left_down) {
            double at = (double)CGEventGetTimestamp(event) * 1e-9;
            if (sm_push_touch_report(
                    at, 0, 0, SM_TOUCH_FLAG_POINTER_RELEASED, 0u, 0u, NULL, NULL, false)) {
                g_swipe.forwarded_left_down = false;
            }
        }
        return event;
    }
    if (type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown) {
        double at = (double)CGEventGetTimestamp(event) * 1e-9;
        sm_swipe_pointer_pressed(at);
        /* Omit SM_TOUCH_FLAG_BUTTON_DOWN: the tap does not subscribe to RightMouseUp or
         * OtherMouseUp, so only left-button presses may latch SwipeGate.cached_pointer_down. */
        if (g_swipe.forwarded_touch_seq) {
            (void)sm_push_touch_report(
                at, 0, 0, SM_TOUCH_FLAG_POINTER_PRESSED, 0u, 0u, NULL, NULL, false
            );
        }
        return event;
    }
    if (type == kCGEventScrollWheel) {
        if (!g_swipe.suppress_scroll || !sm_suppress_is_armed(&g_swipe.scroll)) {
            return event;
        }
        uint64_t raw_ts = CGEventGetTimestamp(event);
        if (raw_ts == 0ull) {
            return event;
        }
        double at = (double)raw_ts * 1e-9;
        SmScrollEvent scroll = sm_scroll_event_from_cg(event);
        bool drop = sm_suppress_should_suppress_scroll(&g_swipe.scroll, at, scroll);
        sm_swipe_sync_scroll_reset(at);
        return drop ? NULL : event;
    }
    if (type != (CGEventType)NSEventTypeGesture) {
        return event;
    }

    @autoreleasepool {
        NSEvent *ns_event = [NSEvent eventWithCGEvent:event];
        if (ns_event == nil) {
            return event;
        }
        bool touches_ok = false;
        bool all_touches_threw = false;
        NSSet<NSTouch *> *touches =
            sm_swipe_event_touches(ns_event, &touches_ok, &all_touches_threw);
        if (!touches_ok) {
            if (all_touches_threw && !g_swipe_logged_all_touches_throw) {
                g_swipe_logged_all_touches_throw = true;
                sm_log(
                    "spaceman: swipes: ignoring gesture event (type %lu) whose allTouches raised "
                    "an exception",
                    (unsigned long)ns_event.type
                );
            }
            return event;
        }
        SmCollectedTouches collected;
        bool has_trackpad_frame = sm_swipe_collect_touches(touches, &collected);
        if (collected.threw && !g_swipe_logged_position_throw) {
            g_swipe_logged_position_throw = true;
            sm_log(
                "spaceman: swipes: ignoring indirect touch whose normalizedPosition raised an "
                "exception"
            );
        }
        if (!has_trackpad_frame) {
            return event;
        }

        double at = ns_event.timestamp;
        SmTouchPt *pts = collected.pts;
        uint64_t *ids = collected.ids;
        size_t count = collected.count;
        size_t began = collected.began;
        bool lifted = collected.lifted;
        bool identified = collected.identified;

        size_t id_count = identified ? count : 0u;
        bool live_down = sm_pointer_button_down();

        double stale_limit = sm_swipe_stale_limit();
        bool stale = !g_swipe.has_last_frame
            || !(at >= g_swipe.last_frame && at - g_swipe.last_frame <= stale_limit);
        bool all_new = sm_filter_are_all_new(&g_swipe.filter, ids, id_count);
        bool boundary = (count == 0u) || !g_swipe.touching || stale || all_new;
        if (boundary && !live_down) {
            g_swipe.left_button_down = false;
        }
        bool button_down = g_swipe.left_button_down || live_down;

        /* Advance synchronous ScrollSuppressor and SpaceSlide mirrors before emitting to Blood. */
        sm_suppress_note_raw_report(&g_swipe.scroll, count, began, all_new);
        if (g_swipe.scrub_mode
            && g_swipe.scrub.state == SM_SCRUB_ACTIVE
            && count >= 2u
            && (began == count || all_new)
            && sm_fingers_of(count) != g_swipe.scroll.fingers) {
            bool ignored_restart = false;
            sm_scrub_reset(&g_swipe.scrub);
            sm_filter_reset(&g_swipe.filter);
            sm_fire_reset(&g_swipe.fire);
            sm_suppress_reset(&g_swipe.scroll);
            g_swipe.suppressed = false;
            g_swipe.sliding_spaces = false;
            sm_space_slide_reset(&g_swipe.space_slide);
            g_swipe.has_last_space_note = false;
            g_swipe.last_space_note = 0.0;
            g_swipe.space_gesture_note_due = false;
            (void)sm_filter_accept(
                &g_swipe.filter,
                at,
                count,
                began,
                lifted,
                ids,
                id_count,
                SM_SWIPE_STALE_SECONDS,
                &ignored_restart
            );
            sm_swipe_feed_frame(at, pts, count, button_down, lifted);
        } else {
            bool restart = false;
            if (!sm_filter_accept(
                    &g_swipe.filter,
                    at,
                    count,
                    began,
                    lifted,
                    ids,
                    id_count,
                    stale_limit,
                    &restart)) {
                g_swipe.has_last_frame = true;
                g_swipe.last_frame = at;
                g_swipe.fire.has_last = true;
                g_swipe.fire.last_at = at;
                g_swipe.scrub.has_last = true;
                g_swipe.scrub.last_at = at;
                sm_suppress_hold(&g_swipe.scroll, at);
                if (g_swipe.sliding_spaces) {
                    g_swipe.space_gesture_note_due = true;
                }
            } else {
                if (restart) {
                    if (g_swipe.scrub_mode) {
                        sm_scrub_reset(&g_swipe.scrub);
                    }
                    sm_swipe_feed_frame(at, NULL, 0u, button_down, false);
                }
                sm_swipe_feed_frame(at, pts, count, button_down, lifted);
            }
        }
        sm_swipe_sync_scroll_reset(at);

        if (g_swipe.space_gesture_note_due) {
            g_swipe.space_gesture_note_due = false;
            spaceman_mac_note_space_gesture();
        }

        /* Skip waking Blood for 0/1/2-finger frames (and sequences already suppressed by a
         * pointer press before reaching 3 fingers) when no >=3-finger sequence is open in
         * Blood's SwipeGate. Once opened (including 5+ fingers that spend Swipe.Tracker),
         * forward every frame until an accepted lift clears `g_swipe.touching`. */
        bool starting_forward = !g_swipe.forwarded_touch_seq;
        bool should_forward = g_swipe.forwarded_touch_seq
            || (count >= 3u && !g_swipe.suppressed);
        if (!should_forward) {
            if (g_swipe.forwarded_left_down && !g_swipe.left_button_down && !live_down) {
                if (sm_push_touch_report(
                        at, 0, 0, SM_TOUCH_FLAG_POINTER_RELEASED, 0u, 0u, NULL, NULL, false)) {
                    g_swipe.forwarded_left_down = false;
                }
            }
            return event;
        }

        bool natural = sm_natural_scrolling(starting_forward || (boundary && count > 0u));
        CGPoint loc = CGEventGetLocation(event);
        int32_t ptr_x = sm_round_i32(loc.x);
        int32_t ptr_y = sm_round_i32(loc.y);
        uint8_t flags = 0u;
        if (lifted) {
            flags |= SM_TOUCH_FLAG_LIFTED;
        }
        if (live_down) {
            flags |= SM_TOUCH_FLAG_BUTTON_DOWN;
        }
        if (natural) {
            flags |= SM_TOUCH_FLAG_NATURAL_SCROLL;
        }
        if (identified && count > 0u) {
            flags |= SM_TOUCH_FLAG_HAS_IDS;
        }
        if (sm_push_touch_report(
                at, ptr_x, ptr_y, flags, (uint8_t)began, (uint8_t)count, pts,
                identified ? ids : NULL, false)) {
            g_swipe.forwarded_touch_seq = g_swipe.touching;
            if ((starting_forward || boundary) && !live_down) {
                g_swipe.forwarded_left_down = false;
            }
        }
    }

    return event;
}

static void sm_swipe_teardown_one(CFMachPortRef *tap, CFRunLoopSourceRef *source, CFRunLoopRef rl) {
    if (*tap != NULL) {
        CGEventTapEnable(*tap, false);
    }
    if (*source != NULL) {
        if (rl != NULL) {
            CFRunLoopRemoveSource(rl, *source, kCFRunLoopCommonModes);
        }
        CFRelease(*source);
        *source = NULL;
    }
    if (*tap != NULL) {
        CFMachPortInvalidate(*tap);
        CFRelease(*tap);
        *tap = NULL;
    }
}

static void sm_swipe_stop(void) {
    g_swipe.active = false;
    CFRunLoopRef main_rl = CFRunLoopGetMain();
    sm_swipe_teardown_one(&g_swipe.scroll_tap, &g_swipe.scroll_source, main_rl);
    sm_swipe_teardown_one(&g_swipe.listen_tap, &g_swipe.listen_source, main_rl);
    g_swipe.suppress_scroll = false;
    sm_swipe_reset_tracking();
}

static int32_t sm_swipe_install_one(
    CGEventTapOptions options,
    CGEventMask mask,
    CFRunLoopRef main_rl,
    CFMachPortRef *out_tap,
    CFRunLoopSourceRef *out_source
) {
    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap,
        kCGHeadInsertEventTap,
        options,
        mask,
        sm_swipe_tap_callback,
        NULL
    );
    if (tap == NULL) {
        return SM_ERR_PERMISSION;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return SM_ERR_FAILED;
    }
    *out_tap = tap;
    *out_source = source;
    CFRunLoopAddSource(main_rl, source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    return SM_OK;
}

static void sm_swipe_tap_masks(
    bool suppress_scroll,
    CGEventMask *out_listen,
    CGEventMask *out_scroll
) {
    /* #951: Gesture and mouse events MUST stay strictly ListenOnly. */
    CGEventMask listen_mask = (1ULL << (uint32_t)NSEventTypeGesture)
        | (1ULL << kCGEventLeftMouseDown)
        | (1ULL << kCGEventLeftMouseDragged)
        | (1ULL << kCGEventLeftMouseUp);
    if (suppress_scroll) {
        listen_mask |= (1ULL << kCGEventRightMouseDown) | (1ULL << kCGEventOtherMouseDown);
    }
    *out_listen = listen_mask;
    /* Separate active tap seeing ONLY ScrollWheel. */
    *out_scroll = suppress_scroll ? (1ULL << kCGEventScrollWheel) : 0ULL;
}

static bool sm_swipe_tap_is_healthy(CFMachPortRef tap, CFRunLoopSourceRef source) {
    return tap != NULL
        && source != NULL
        && CFMachPortIsValid(tap) != 0
        && CFRunLoopSourceIsValid(source) != 0
        && CGEventTapIsEnabled(tap);
}

/* Whether every installed tap port and run-loop source is still valid and every tap enabled.
 * macOS can invalidate or disable a tap without delivering a disabled event, or ignore the
 * callback's one re-enable, which would otherwise leave swipes dead until relaunch (#1033). */
static bool sm_swipe_is_healthy(void) {
    if (!g_swipe.active) {
        return false;
    }
    if (!sm_swipe_tap_is_healthy(g_swipe.listen_tap, g_swipe.listen_source)) {
        return false;
    }
    if (g_swipe.suppress_scroll
        && !sm_swipe_tap_is_healthy(g_swipe.scroll_tap, g_swipe.scroll_source)) {
        return false;
    }
    return true;
}

uint8_t spaceman_mac_swipes_is_healthy(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    return sm_swipe_is_healthy() ? 1u : 0u;
}

int32_t spaceman_mac_swipes_configure(const SmSwipeConfig *config) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (config == NULL) {
        return SM_ERR_INVALID;
    }
    if (config->enabled == 0) {
        sm_swipe_stop();
        return SM_OK;
    }
    if (config->fingers != 3u && config->fingers != 4u) {
        return SM_ERR_INVALID;
    }

    bool want_suppress = (config->suppress_scroll != 0);
    bool want_scrub = (config->scrub_mode != 0);
    double threshold = (double)config->threshold_pct / 100.0;

    if (g_swipe.active && g_swipe.suppress_scroll == want_suppress && sm_swipe_is_healthy()) {
        if (g_swipe.scroll.fingers != config->fingers) {
            sm_scrub_reset(&g_swipe.scrub);
        }
        sm_suppress_set_fingers(&g_swipe.scroll, config->fingers);
        g_swipe.fire.threshold = threshold;
        if (g_swipe.scrub_mode != want_scrub) {
            g_swipe.scrub_mode = want_scrub;
            sm_fire_reset(&g_swipe.fire);
            sm_scrub_reset(&g_swipe.scrub);
            sm_suppress_reset(&g_swipe.scroll);
        }
        sm_swipe_sync_scroll_reset(0.0);
        return SM_OK;
    }

    sm_swipe_stop();

    CFRunLoopRef main_rl = CFRunLoopGetMain();
    if (main_rl == NULL) {
        return SM_ERR_UNAVAILABLE;
    }

    sm_suppress_init(&g_swipe.scroll, config->fingers);
    g_swipe.last_seen_reset_gen = g_swipe.scroll.reset_gen;
    sm_filter_reset(&g_swipe.filter);
    sm_fire_reset(&g_swipe.fire);
    sm_scrub_reset(&g_swipe.scrub);
    g_swipe.fire.threshold = threshold;
    g_swipe.suppress_scroll = want_suppress;
    g_swipe.scrub_mode = want_scrub;
    g_swipe.active = true;

    CGEventMask listen_mask = 0ULL;
    CGEventMask scroll_mask = 0ULL;
    sm_swipe_tap_masks(want_suppress, &listen_mask, &scroll_mask);

    int32_t rc = sm_swipe_install_one(
        kCGEventTapOptionListenOnly,
        listen_mask,
        main_rl,
        &g_swipe.listen_tap,
        &g_swipe.listen_source
    );
    if (rc != SM_OK) {
        sm_swipe_stop();
        return rc;
    }

    if (scroll_mask != 0ULL) {
        rc = sm_swipe_install_one(
            kCGEventTapOptionDefault,
            scroll_mask,
            main_rl,
            &g_swipe.scroll_tap,
            &g_swipe.scroll_source
        );
        if (rc != SM_OK) {
            sm_swipe_stop();
            return rc;
        }
    }

    return SM_OK;
}

void spaceman_mac_swipes_note(uint8_t kind, double at_sec) {
    if (!sm_is_main_thread()) {
        return;
    }
    if (kind == SM_SWIPE_NOTE_HOLD) {
        /* Ignore delayed Hold notes older than the live synchronous mirror's last_at so a
         * queued partial report cannot call sm_suppress_reset mid-swipe. */
        if (g_swipe.scroll.kind == SM_TOUCH_ACTIVE && at_sec < g_swipe.scroll.active.last_at) {
            return;
        }
        if (g_swipe.scroll.kind == SM_TOUCH_SPENT && at_sec < g_swipe.scroll.spent_last_at) {
            return;
        }
        sm_suppress_hold(&g_swipe.scroll, at_sec);
        sm_swipe_sync_scroll_reset(at_sec);
    } else if (kind == SM_SWIPE_NOTE_SCRUB_COMMIT) {
        /* The tap callback calls sm_suppress_note_scrub_committed synchronously on every scrub
         * release. Ignore delayed or duplicate notes that are already recorded, precede a newer
         * touch frame, or precede/match a scroll-suppression reset (pointer press, new 2-finger
         * gesture, cancel, or tap reset) so a stale note cannot re-arm against a newer gesture. */
        if (!g_swipe.active || !g_swipe.scrub_mode) {
            return;
        }
        if (g_swipe.has_last_scrub_commit && at_sec <= g_swipe.last_scrub_commit_at) {
            return;
        }
        if (g_swipe.has_last_scroll_reset && at_sec <= g_swipe.last_scroll_reset_at) {
            return;
        }
        if (g_swipe.has_last_frame && at_sec < g_swipe.last_frame) {
            return;
        }
        sm_swipe_record_scrub_commit(at_sec);
        if (g_swipe.touching && g_swipe.last_touch_count > 0u) {
            sm_suppress_note_scrub_committed(
                &g_swipe.scroll, at_sec, g_swipe.last_touches, g_swipe.last_touch_count
            );
        } else {
            sm_suppress_note_scrub_committed(&g_swipe.scroll, at_sec, NULL, 0u);
        }
    } else if (kind == SM_SWIPE_NOTE_RESET) {
        sm_suppress_reset(&g_swipe.scroll);
        sm_swipe_sync_scroll_reset(at_sec);
    }
}

SM_TEST_HOOK int32_t spaceman_mac_test_swipe_tap_masks(
    uint8_t suppress_scroll,
    uint64_t *out_masks,
    uint64_t out_cap
) {
    if (out_masks == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_cap < 4u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    CGEventMask listen_mask = 0ULL;
    CGEventMask scroll_mask = 0ULL;
    sm_swipe_tap_masks(suppress_scroll != 0u, &listen_mask, &scroll_mask);
    out_masks[0] = (uint64_t)listen_mask;
    out_masks[1] = (uint64_t)scroll_mask;
    out_masks[2] = 1ULL << (uint32_t)NSEventTypeGesture;
    out_masks[3] = 1ULL << kCGEventScrollWheel;
    return SM_OK;
}

SM_TEST_HOOK int32_t spaceman_mac_test_scroll_event_from_cg(
    uint8_t pixel_units,
    int32_t wheel1,
    int32_t wheel2,
    int64_t phase,
    int64_t momentum,
    uint32_t *out_meta,
    uint64_t out_meta_cap,
    double *out_dx,
    double *out_dy
) {
    if (out_meta == NULL || out_dx == NULL || out_dy == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_meta_cap < 4u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    CGEventRef ev = (pixel_units != 0u)
        ? CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2u, wheel1, wheel2)
        : CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1u, wheel1);
    if (ev == NULL) {
        return SM_ERR_FAILED;
    }
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventScrollPhase, phase);
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventMomentumPhase, momentum);
    SmScrollEvent parsed = sm_scroll_event_from_cg(ev);
    CFRelease(ev);

    bool consts_ok = SM_SCROLL_PHASE_BEGAN == (uint32_t)kCGScrollPhaseBegan
        && SM_SCROLL_PHASE_CHANGED == (uint32_t)kCGScrollPhaseChanged
        && SM_SCROLL_PHASE_ENDED == (uint32_t)kCGScrollPhaseEnded
        && SM_SCROLL_PHASE_CANCELLED == (uint32_t)kCGScrollPhaseCancelled
        && SM_SCROLL_PHASE_MAY_BEGIN == (uint32_t)kCGScrollPhaseMayBegin
        && SM_MOMENTUM_NONE == (uint32_t)kCGMomentumScrollPhaseNone
        && SM_MOMENTUM_BEGIN == (uint32_t)kCGMomentumScrollPhaseBegin
        && SM_MOMENTUM_CONTINUE == (uint32_t)kCGMomentumScrollPhaseContinue
        && SM_MOMENTUM_END == (uint32_t)kCGMomentumScrollPhaseEnd;
    out_meta[0] = parsed.is_continuous ? 1u : 0u;
    out_meta[1] = parsed.phase;
    out_meta[2] = parsed.momentum;
    out_meta[3] = consts_ok ? 1u : 0u;
    *out_dx = parsed.delta_x;
    *out_dy = parsed.delta_y;
    return SM_OK;
}

typedef struct {
    NSTouchType type;
    NSTouchPhase phase;
    NSPoint pos;
    uint64_t identity_num;
    bool has_identity;
    bool throw_on_pos;
    uint32_t *pos_calls;
} SmTestTouchSpec;

typedef struct {
    NSEventType type;
    uint32_t *all_touches_calls;
} SmTestEventSpec;

static const char kSmTestTouchSpecKey = 0;
static const char kSmTestEventSpecKey = 0;
static const char kSmTestEventSetKey = 0;

static SmTestTouchSpec sm_test_touch_spec(id obj) {
    SmTestTouchSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(obj, &kSmTestTouchSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    return spec;
}

static NSTouchType sm_test_touch_type(id self, SEL _cmd) {
    (void)_cmd;
    return sm_test_touch_spec(self).type;
}

static NSTouchPhase sm_test_touch_phase(id self, SEL _cmd) {
    (void)_cmd;
    return sm_test_touch_spec(self).phase;
}

static NSPoint sm_test_touch_normalized_position(id self, SEL _cmd) {
    (void)_cmd;
    SmTestTouchSpec spec = sm_test_touch_spec(self);
    if (spec.pos_calls != NULL) {
        *spec.pos_calls += 1u;
    }
    if (spec.throw_on_pos) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Cannot get normalizedPosition for this type of NSTouch"];
    }
    return spec.pos;
}

static id sm_test_touch_identity(id self, SEL _cmd) {
    (void)_cmd;
    SmTestTouchSpec spec = sm_test_touch_spec(self);
    return spec.has_identity ? @(spec.identity_num) : nil;
}

static NSEventType sm_test_event_type(id self, SEL _cmd) {
    (void)_cmd;
    SmTestEventSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(self, &kSmTestEventSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    return spec.type;
}

static NSSet *sm_test_event_all_touches(id self, SEL _cmd) {
    (void)_cmd;
    SmTestEventSpec spec;
    memset(&spec, 0, sizeof(spec));
    NSValue *val = objc_getAssociatedObject(self, &kSmTestEventSpecKey);
    if (val != nil) {
        [val getValue:&spec size:sizeof(spec)];
    }
    if (spec.all_touches_calls != NULL) {
        *spec.all_touches_calls += 1u;
    }
    NSSet *set = objc_getAssociatedObject(self, &kSmTestEventSetKey);
    return set != nil ? set : [NSSet set];
}

static NSTouch *sm_test_make_touch(Class cls, SmTestTouchSpec spec) {
    id obj = [[cls alloc] init];
    NSValue *val = [NSValue valueWithBytes:&spec objCType:@encode(SmTestTouchSpec)];
    objc_setAssociatedObject(obj, &kSmTestTouchSpecKey, val, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return (NSTouch *)obj;
}

static NSEvent *sm_test_make_event(Class cls, SmTestEventSpec spec, NSSet *touches) {
    id obj = [[cls alloc] init];
    NSValue *val = [NSValue valueWithBytes:&spec objCType:@encode(SmTestEventSpec)];
    objc_setAssociatedObject(obj, &kSmTestEventSpecKey, val, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (touches != nil) {
        objc_setAssociatedObject(obj, &kSmTestEventSetKey, touches, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return (NSEvent *)obj;
}

SM_TEST_HOOK int32_t spaceman_mac_test_swipe_collect_touches(void) {
    static Class touch_cls = Nil;
    static Class event_cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        touch_cls = objc_allocateClassPair([NSObject class], "SmTestFakeTouch", 0u);
        if (touch_cls != Nil) {
            class_addMethod(touch_cls, @selector(type), (IMP)sm_test_touch_type, "q@:");
            class_addMethod(touch_cls, @selector(phase), (IMP)sm_test_touch_phase, "Q@:");
            class_addMethod(
                touch_cls, @selector(normalizedPosition),
                (IMP)sm_test_touch_normalized_position, "{CGPoint=dd}@:"
            );
            class_addMethod(touch_cls, @selector(identity), (IMP)sm_test_touch_identity, "@@:");
            objc_registerClassPair(touch_cls);
        }
        event_cls = objc_allocateClassPair([NSObject class], "SmTestFakeEvent", 0u);
        if (event_cls != Nil) {
            class_addMethod(event_cls, @selector(type), (IMP)sm_test_event_type, "Q@:");
            class_addMethod(
                event_cls, @selector(allTouches), (IMP)sm_test_event_all_touches, "@@:"
            );
            objc_registerClassPair(event_cls);
        }
    });
    if (touch_cls == Nil || event_cls == Nil) {
        return 1;
    }

    @autoreleasepool {
        SmCollectedTouches out;

        /* 1. NULL output is rejected; empty set still returns true (preserves empty frames). */
        if (sm_swipe_collect_touches([NSSet set], NULL)) {
            return 2;
        }
        if (!sm_swipe_collect_touches([NSSet set], &out)
            || out.count != 0u || out.began != 0u || out.lifted || !out.identified
            || out.saw_supported || out.saw_unsupported || out.threw) {
            return 3;
        }

        /* 2. Direct-only Began touch is skipped without calling normalizedPosition. */
        uint32_t direct_calls = 0u;
        NSTouch *d_began = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint(0.5, 0.5),
            .identity_num = 1ull,
            .has_identity = true,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        if (sm_swipe_collect_touches([NSSet setWithObject:d_began], &out)
            || direct_calls != 0u || out.count != 0u || out.began != 0u || out.lifted
            || out.saw_supported || !out.saw_unsupported || out.threw) {
            return 4;
        }

        /* 3. Direct-only Ended/Cancelled touches do not report a trackpad lift. */
        NSTouch *d_ended = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseEnded,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        NSTouch *d_cancelled = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeDirect,
            .phase = NSTouchPhaseCancelled,
            .throw_on_pos = true,
            .pos_calls = &direct_calls,
        });
        if (sm_swipe_collect_touches([NSSet setWithObjects:d_ended, d_cancelled, nil], &out)
            || direct_calls != 0u || out.lifted || out.count != 0u || out.threw) {
            return 5;
        }

        /* 4. Unknown future NSTouchType is skipped without calling normalizedPosition. */
        uint32_t unknown_calls = 0u;
        NSTouch *u_moved = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = (NSTouchType)99,
            .phase = NSTouchPhaseMoved,
            .throw_on_pos = true,
            .pos_calls = &unknown_calls,
        });
        if (sm_swipe_collect_touches([NSSet setWithObject:u_moved], &out)
            || unknown_calls != 0u || out.count != 0u || out.threw) {
            return 6;
        }

        /* 5. Mixed indirect + direct touches keep only the indirect contacts and flags. */
        uint32_t ind_calls = 0u;
        NSTouch *i1 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint(0.25, 0.5),
            .identity_num = 11ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSTouch *i2 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.5, 0.5),
            .identity_num = 12ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSTouch *i3 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseStationary,
            .pos = NSMakePoint(0.75, 0.25),
            .identity_num = 13ull,
            .has_identity = true,
            .pos_calls = &ind_calls,
        });
        NSSet *mixed = [NSSet setWithObjects:i1, i2, i3, d_began, d_ended, nil];
        if (!sm_swipe_collect_touches(mixed, &out)
            || direct_calls != 0u || ind_calls != 3u
            || out.count != 3u || out.began != 1u || out.lifted || !out.identified
            || !out.saw_supported || !out.saw_unsupported || out.threw) {
            return 7;
        }
        double sum_x = out.pts[0].x + out.pts[1].x + out.pts[2].x;
        double sum_y = out.pts[0].y + out.pts[1].y + out.pts[2].y;
        if (fabs(sum_x - 1.5) > 1e-9 || fabs(sum_y - 1.25) > 1e-9) {
            return 8;
        }

        /* 6. Indirect-only touches whose normalizedPosition throws are caught and ignored. */
        uint32_t throw_calls = 0u;
        NSTouch *t1 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .throw_on_pos = true,
            .pos_calls = &throw_calls,
        });
        NSTouch *t2 = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .throw_on_pos = true,
            .pos_calls = &throw_calls,
        });
        if (sm_swipe_collect_touches([NSSet setWithObjects:t1, t2, nil], &out)
            || throw_calls != 2u || out.count != 0u || out.began != 0u || out.lifted
            || out.saw_supported || !out.saw_unsupported || !out.threw) {
            return 9;
        }

        /* 7. Mixed valid indirect + throwing indirect Began keeps valid touches and began <= count. */
        if (!sm_swipe_collect_touches([NSSet setWithObjects:i2, i3, t1, nil], &out)
            || out.count != 2u || out.began != 0u || out.lifted || !out.identified
            || !out.saw_supported || !out.saw_unsupported || !out.threw) {
            return 10;
        }

        /* 8. Non-finite indirect coordinates are ignored without setting threw. */
        NSTouch *nan_touch = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseBegan,
            .pos = NSMakePoint((CGFloat)NAN, 0.5),
        });
        NSTouch *inf_touch = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.5, (CGFloat)INFINITY),
        });
        if (sm_swipe_collect_touches([NSSet setWithObjects:nan_touch, inf_touch, nil], &out)
            || out.count != 0u || out.began != 0u || out.threw) {
            return 11;
        }

        /* 9. Indirect Ended reports lifted without reading normalizedPosition. */
        uint32_t end_calls = 0u;
        NSTouch *i_ended = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseEnded,
            .throw_on_pos = true,
            .pos_calls = &end_calls,
        });
        if (!sm_swipe_collect_touches([NSSet setWithObject:i_ended], &out)
            || end_calls != 0u || out.count != 0u || !out.lifted || out.threw) {
            return 12;
        }

        /* 10. Indirect touch with nil identity clears identified. */
        NSTouch *no_id = sm_test_make_touch(touch_cls, (SmTestTouchSpec){
            .type = NSTouchTypeIndirect,
            .phase = NSTouchPhaseMoved,
            .pos = NSMakePoint(0.1, 0.2),
            .has_identity = false,
        });
        if (!sm_swipe_collect_touches([NSSet setWithObject:no_id], &out)
            || out.count != 1u || out.identified || out.ids[0] != 0ull) {
            return 13;
        }

        /* 11. More than SM_TOUCH_MAX_CONTACTS indirect touches are capped cleanly. */
        uint32_t cap_calls = 0u;
        NSMutableSet *many = [NSMutableSet setWithCapacity:SM_TOUCH_MAX_CONTACTS + 2u];
        for (size_t k = 0u; k < SM_TOUCH_MAX_CONTACTS + 2u; k += 1u) {
            [many addObject:sm_test_make_touch(touch_cls, (SmTestTouchSpec){
                .type = NSTouchTypeIndirect,
                .phase = NSTouchPhaseMoved,
                .pos = NSMakePoint(0.2, 0.3),
                .identity_num = (uint64_t)(100u + k),
                .has_identity = true,
                .pos_calls = &cap_calls,
            })];
        }
        if (!sm_swipe_collect_touches(many, &out)
            || out.count != SM_TOUCH_MAX_CONTACTS || cap_calls != SM_TOUCH_MAX_CONTACTS) {
            return 14;
        }

        /* 12. sm_swipe_event_touches skips nil and DirectTouch, catches real AppKit assertions on
         * non-gesture NSEvents, and returns touches for NSEventTypeGesture. */
        bool ok = true;
        bool threw = false;
        if (sm_swipe_event_touches(nil, &ok, &threw) != nil || ok || threw) {
            return 15;
        }
        uint32_t ev_calls = 0u;
        NSEvent *direct_ev = sm_test_make_event(
            event_cls,
            (SmTestEventSpec){ .type = NSEventTypeDirectTouch, .all_touches_calls = &ev_calls },
            [NSSet setWithObject:d_began]
        );
        if (sm_swipe_event_touches(direct_ev, &ok, &threw) != nil
            || ok || threw || ev_calls != 0u) {
            return 16;
        }
        NSEvent *other_ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                               location:NSZeroPoint
                                          modifierFlags:0
                                              timestamp:1.0
                                           windowNumber:0
                                                context:nil
                                                subtype:0
                                                  data1:0
                                                  data2:0];
        if (other_ev == nil
            || sm_swipe_event_touches(other_ev, &ok, &threw) != nil
            || ok || !threw) {
            return 17;
        }
        threw = false;
        NSEvent *gesture_ev = sm_test_make_event(
            event_cls,
            (SmTestEventSpec){ .type = NSEventTypeGesture, .all_touches_calls = &ev_calls },
            [NSSet setWithObject:i1]
        );
        NSSet<NSTouch *> *got = sm_swipe_event_touches(gesture_ev, &ok, &threw);
        if (!ok || threw || ev_calls != 1u || got == nil || got.count != 1u) {
            return 18;
        }
    }
    return 0;
}

static int32_t sm_swipe_test_emit(
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *written,
    uint8_t byte
) {
    if (*written >= out_cap) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (out == NULL || *written >= (uint64_t)INT32_MAX) {
        return SM_ERR_INVALID;
    }
    out[(*written)++] = byte;
    return SM_OK;
}

static bool sm_swipe_test_read_pts(
    SmReader *r,
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS],
    size_t *out_count
) {
    uint8_t count = 0u;
    if (!sm_read_u8(r, &count) || count > SM_TOUCH_MAX_CONTACTS) {
        return false;
    }
    for (uint8_t i = 0u; i < count; i++) {
        if (!sm_read_f64(r, &pts[i].x) || !sm_read_f64(r, &pts[i].y)) {
            return false;
        }
    }
    *out_count = (size_t)count;
    return true;
}

static bool sm_swipe_test_read_ids(
    SmReader *r,
    uint64_t ids[SM_TOUCH_MAX_CONTACTS],
    size_t *out_count
) {
    uint8_t count = 0u;
    if (!sm_read_u8(r, &count) || count > SM_TOUCH_MAX_CONTACTS) {
        return false;
    }
    for (uint8_t i = 0u; i < count; i++) {
        if (!sm_read_u64(r, &ids[i])) {
            return false;
        }
    }
    *out_count = (size_t)count;
    return true;
}

SM_TEST_HOOK int32_t spaceman_mac_test_touch_filter(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap
) {
    if (payload_len > 0u && payload == NULL) {
        return SM_ERR_INVALID;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint32_t op_count = 0u;
    if (!sm_read_u32(&r, &op_count)
        || op_count > sm_reader_remaining(&r)
        || op_count > (uint32_t)INT32_MAX) {
        return SM_ERR_INVALID;
    }

    SmTouchFilter filter;
    sm_filter_reset(&filter);
    uint64_t ids[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_filter_reset(&filter);
                break;
            case 1u: {
                double at = 0.0;
                uint8_t count = 0u;
                uint8_t began = 0u;
                double stale_limit = 0.0;
                size_t id_count = 0u;
                bool ok = true;
                if (!sm_read_f64(&r, &at)
                    || !sm_read_u8(&r, &count)
                    || count > SM_TOUCH_MAX_CONTACTS
                    || !sm_read_u8(&r, &began)) {
                    return SM_ERR_INVALID;
                }
                bool lifted = sm_read_bool_ok(&r, &ok);
                if (!ok
                    || !sm_read_f64(&r, &stale_limit)
                    || !sm_swipe_test_read_ids(&r, ids, &id_count)) {
                    return SM_ERR_INVALID;
                }
                bool restart = false;
                bool accepted = sm_filter_accept(
                    &filter,
                    at,
                    (size_t)count,
                    (size_t)began,
                    lifted,
                    id_count > 0u ? ids : NULL,
                    id_count,
                    stale_limit,
                    &restart
                );
                uint8_t code = accepted ? (restart ? 2u : 1u) : 0u;
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, code);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            case 2u: {
                size_t id_count = 0u;
                if (!sm_swipe_test_read_ids(&r, ids, &id_count)) {
                    return SM_ERR_INVALID;
                }
                bool all_new = sm_filter_are_all_new(&filter, id_count > 0u ? ids : NULL, id_count);
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, all_new ? 1u : 0u);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            default:
                return SM_ERR_INVALID;
        }
    }
    if (sm_reader_remaining(&r) != 0u) {
        return SM_ERR_INVALID;
    }
    return (int32_t)written;
}

SM_TEST_HOOK int32_t spaceman_mac_test_fire_tracker(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap
) {
    if (payload_len > 0u && payload == NULL) {
        return SM_ERR_INVALID;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    double threshold = 0.0;
    uint32_t op_count = 0u;
    if (!sm_read_f64(&r, &threshold)
        || !isfinite(threshold)
        || threshold <= 0.0
        || !sm_read_u32(&r, &op_count)
        || op_count > sm_reader_remaining(&r)
        || op_count > (uint32_t)INT32_MAX) {
        return SM_ERR_INVALID;
    }

    SmFireTracker tracker;
    sm_fire_reset(&tracker);
    tracker.threshold = threshold;
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_fire_reset(&tracker);
                break;
            case 1u: {
                double next = 0.0;
                if (!sm_read_f64(&r, &next) || !isfinite(next) || next <= 0.0) {
                    return SM_ERR_INVALID;
                }
                tracker.threshold = next;
                break;
            }
            case 2u: {
                double at = 0.0;
                if (!sm_read_f64(&r, &at)) {
                    return SM_ERR_INVALID;
                }
                tracker.has_last = true;
                tracker.last_at = at;
                break;
            }
            case 3u: {
                double at = 0.0;
                size_t count = 0u;
                if (!sm_read_f64(&r, &at) || !sm_swipe_test_read_pts(&r, pts, &count)) {
                    return SM_ERR_INVALID;
                }
                uint8_t fired = sm_fire_frame(&tracker, at, count > 0u ? pts : NULL, count);
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, fired);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            default:
                return SM_ERR_INVALID;
        }
    }
    if (sm_reader_remaining(&r) != 0u) {
        return SM_ERR_INVALID;
    }
    return (int32_t)written;
}

SM_TEST_HOOK int32_t spaceman_mac_test_space_slide(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap
) {
    if (payload_len > 0u && payload == NULL) {
        return SM_ERR_INVALID;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint32_t op_count = 0u;
    if (!sm_read_u32(&r, &op_count)
        || op_count > sm_reader_remaining(&r)
        || op_count > (uint32_t)INT32_MAX) {
        return SM_ERR_INVALID;
    }

    SmSpaceSlide slide;
    sm_space_slide_reset(&slide);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_space_slide_reset(&slide);
                break;
            case 1u: {
                size_t count = 0u;
                if (!sm_swipe_test_read_pts(&r, pts, &count)) {
                    return SM_ERR_INVALID;
                }
                bool sliding = sm_space_slide_frame(&slide, count > 0u ? pts : NULL, count);
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, sliding ? 1u : 0u);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            default:
                return SM_ERR_INVALID;
        }
    }
    if (sm_reader_remaining(&r) != 0u) {
        return SM_ERR_INVALID;
    }
    return (int32_t)written;
}

SM_TEST_HOOK int32_t spaceman_mac_test_scrub_tracker(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap
) {
    if (payload_len > 0u && payload == NULL) {
        return SM_ERR_INVALID;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint8_t expected_fingers = 0u;
    uint32_t op_count = 0u;
    if (!sm_read_u8(&r, &expected_fingers)
        || (expected_fingers != 3u && expected_fingers != 4u)
        || !sm_read_u32(&r, &op_count)
        || op_count > sm_reader_remaining(&r)
        || op_count > (uint32_t)INT32_MAX) {
        return SM_ERR_INVALID;
    }

    SmScrubTracker tracker;
    sm_scrub_reset(&tracker);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_scrub_reset(&tracker);
                break;
            case 1u:
                sm_scrub_cancel(&tracker);
                break;
            case 2u: {
                double at = 0.0;
                if (!sm_read_f64(&r, &at)) {
                    return SM_ERR_INVALID;
                }
                tracker.has_last = true;
                tracker.last_at = at;
                break;
            }
            case 3u: {
                uint8_t next = 0u;
                if (!sm_read_u8(&r, &next) || (next != 3u && next != 4u)) {
                    return SM_ERR_INVALID;
                }
                if (next != expected_fingers) {
                    expected_fingers = next;
                    sm_scrub_reset(&tracker);
                }
                break;
            }
            case 4u: {
                double at = 0.0;
                if (!sm_read_f64(&r, &at)) {
                    return SM_ERR_INVALID;
                }
                bool ok = true;
                bool lifted = sm_read_bool_ok(&r, &ok);
                size_t count = 0u;
                if (!ok || !sm_swipe_test_read_pts(&r, pts, &count)) {
                    return SM_ERR_INVALID;
                }
                bool released = false;
                bool cancelled = false;
                bool active = sm_scrub_frame(
                    &tracker,
                    expected_fingers,
                    at,
                    count > 0u ? pts : NULL,
                    count,
                    lifted,
                    &released,
                    &cancelled
                );
                uint8_t bits = (uint8_t)((active ? 1u : 0u)
                                         | (released ? 2u : 0u)
                                         | (cancelled ? 4u : 0u));
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, bits);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            case 5u: {
                uint8_t active = (tracker.state == SM_SCRUB_ACTIVE) ? 1u : 0u;
                int32_t rc = sm_swipe_test_emit(out, out_cap, &written, active);
                if (rc != SM_OK) {
                    return rc;
                }
                break;
            }
            default:
                return SM_ERR_INVALID;
        }
    }
    if (sm_reader_remaining(&r) != 0u) {
        return SM_ERR_INVALID;
    }
    return (int32_t)written;
}
