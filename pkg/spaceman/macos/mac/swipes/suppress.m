/* Pure `ScrollSuppressor` C mirror and its differential parity test hook.
 *
 * Mirrors `pkg/spaceman/input/suppress.blood`. See `swipes.m` for the parity contract.
 */
#include "swipes/swipes_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 1. Pure `ScrollSuppressor` C mirror (`pkg/spaceman/input/suppress.blood`) */
/* ========================================================================= */

__attribute__((visibility("hidden")))
SmTouchPt sm_swp_centroid(const SmTouchPt *touches, size_t count) {
    double sum_x = 0.0;
    double sum_y = 0.0;
    for (size_t i = 0; i < count; i++) {
        sum_x += touches[i].x;
        sum_y += touches[i].y;
    }
    double denom = (double)count;
    return (SmTouchPt){ .x = sum_x / denom, .y = sum_y / denom };
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_init(SmScrollSuppressor *s, uint8_t fingers) {
    memset(s, 0, sizeof(*s));
    s->fingers = (fingers == 4u) ? 4u : 3u;
    s->kind = SM_TOUCH_IDLE;
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_reset(SmScrollSuppressor *s) {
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

__attribute__((visibility("hidden")))
void sm_swp_suppress_set_fingers(SmScrollSuppressor *s, uint8_t fingers) {
    uint8_t normalized = (fingers == 4u) ? 4u : 3u;
    if (s->fingers != normalized) {
        s->fingers = normalized;
        sm_swp_suppress_reset(s);
    }
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_set_scrub_hold(SmScrollSuppressor *s, bool enabled) {
    s->scrub_hold = enabled;
}

static double sm_suppress_active_stale_seconds(const SmScrollSuppressor *s) {
    return s->scrub_hold ? SM_SCRUB_HOLD_STALE_SECONDS : SM_SWIPE_STALE_SECONDS;
}

__attribute__((visibility("hidden")))
bool sm_swp_suppress_is_armed(const SmScrollSuppressor *s) {
    return s->kind == SM_TOUCH_ACTIVE || s->has_momentum;
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_pointer_pressed(SmScrollSuppressor *s) {
    sm_swp_suppress_reset(s);
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_note_raw_report(
    SmScrollSuppressor *s,
    size_t count,
    size_t began,
    bool all_new
) {
    if (count >= 2u && (began == count || all_new) && sm_swp_fingers_of(count) != s->fingers) {
        sm_swp_suppress_reset(s);
    }
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_hold(SmScrollSuppressor *s, double at) {
    double active_limit = sm_suppress_active_stale_seconds(s);
    if (s->kind == SM_TOUCH_ACTIVE) {
        if (at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->active.last_at
            && at - s->active.last_at <= active_limit) {
            s->active.last_at = fmax(s->active.last_at, at);
        } else {
            sm_swp_suppress_reset(s);
        }
    } else if (s->kind == SM_TOUCH_SPENT) {
        if (at + SM_SCROLL_POST_LIFT_TAIL_SECONDS >= s->spent_last_at
            && at - s->spent_last_at <= SM_SWIPE_STALE_SECONDS) {
            s->spent_last_at = fmax(s->spent_last_at, at);
        } else {
            sm_swp_suppress_reset(s);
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
        sm_swp_suppress_reset(s);
    }
}

__attribute__((visibility("hidden")))
void sm_swp_suppress_note_scrub_committed(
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
        SmTouchPt c = sm_swp_centroid(touches, count);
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

__attribute__((visibility("hidden")))
void sm_swp_suppress_on_frame(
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

    uint8_t fingers = sm_swp_fingers_of(count);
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

    SmTouchPt c = sm_swp_centroid(touches, count);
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

__attribute__((visibility("hidden")))
bool sm_swp_suppress_should_suppress_scroll(
    SmScrollSuppressor *s,
    double at,
    SmScrollEvent ev
) {
    if (!sm_swp_suppress_is_armed(s) || !ev.is_continuous) {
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
            sm_swp_suppress_reset(s);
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
                sm_swp_suppress_reset(s);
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
    sm_swp_suppress_init(&s, initial_fingers);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0;

    for (uint32_t i = 0; i < op_count; i++) {
        uint8_t tag = 0;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_swp_suppress_reset(&s);
                break;
            case 1u:
                sm_swp_suppress_pointer_pressed(&s);
                break;
            case 2u: {
                uint8_t fingers = 0;
                if (!sm_read_u8(&r, &fingers) || (fingers != 3u && fingers != 4u)) {
                    return SM_ERR_INVALID;
                }
                sm_swp_suppress_set_fingers(&s, fingers);
                break;
            }
            case 3u: {
                uint8_t enabled = 0;
                if (!sm_read_u8(&r, &enabled)) {
                    return SM_ERR_INVALID;
                }
                sm_swp_suppress_set_scrub_hold(&s, enabled != 0);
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
                sm_swp_suppress_note_raw_report(&s, (size_t)count, (size_t)began, all_new != 0);
                break;
            }
            case 5u: {
                double at = 0.0;
                if (!sm_read_f64(&r, &at)) {
                    return SM_ERR_INVALID;
                }
                sm_swp_suppress_hold(&s, at);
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
                sm_swp_suppress_note_scrub_committed(&s, at, pts, (size_t)count);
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
                sm_swp_suppress_on_frame(&s, at, pts, (size_t)count, fired != 0);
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
                out[written++] = sm_swp_suppress_should_suppress_scroll(&s, at, ev) ? 1u : 0u;
                break;
            }
            case 9u: {
                if (written >= out_cap || out == NULL) {
                    return SM_ERR_BUFFER_TOO_SMALL;
                }
                if (written >= (uint64_t)INT32_MAX) {
                    return SM_ERR_INVALID;
                }
                out[written++] = sm_swp_suppress_is_armed(&s) ? 1u : 0u;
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
