/* Shared private declarations for `swipes.m` and `swipes/`.
 *
 * See `swipes.m` for the listen-only gesture tap invariant (#951) and the
 * `pkg/spaceman/input/suppress.blood` parity contract.
 */
#pragma once

#include "internal.h"

#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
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

static inline uint8_t sm_swp_fingers_of(size_t count) {
    if (count == 3u) {
        return 3u;
    }
    if (count == 4u) {
        return 4u;
    }
    return 0u;
}

typedef struct SmTouchFilter {
    size_t count;
    size_t id_count;
    uint64_t ids[SM_TOUCH_MAX_CONTACTS];
    bool has_last_report;
    double last_report;
    bool has_short_since;
    double short_since;
} SmTouchFilter;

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

/* Synchronous `SpaceSlide` mirror (`pkg/spaceman/input/swipe.blood`) so horizontal
 * 3/4-finger macOS Space slides publish `space_gesture_at` immediately inside the
 * `kCFRunLoopCommonModes` tap callback (including while menus track). */
typedef struct SmSpaceSlide {
    bool has_anchor;
    size_t count;
    double start_x;
    double start_y;
} SmSpaceSlide;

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

/* Pure `ScrollSuppressor` C mirror (`swipes/suppress.m`). */
__attribute__((visibility("hidden")))
extern SmTouchPt sm_swp_centroid(const SmTouchPt *touches, size_t count);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_init(SmScrollSuppressor *s, uint8_t fingers);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_reset(SmScrollSuppressor *s);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_set_fingers(SmScrollSuppressor *s, uint8_t fingers);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_set_scrub_hold(SmScrollSuppressor *s, bool enabled);
__attribute__((visibility("hidden")))
extern bool sm_swp_suppress_is_armed(const SmScrollSuppressor *s);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_pointer_pressed(SmScrollSuppressor *s);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_note_raw_report(
    SmScrollSuppressor *s,
    size_t count,
    size_t began,
    bool all_new
);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_hold(SmScrollSuppressor *s, double at);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_note_scrub_committed(
    SmScrollSuppressor *s,
    double at,
    const SmTouchPt *touches,
    size_t count
);
__attribute__((visibility("hidden")))
extern void sm_swp_suppress_on_frame(
    SmScrollSuppressor *s,
    double at,
    const SmTouchPt *touches,
    size_t count,
    bool swipe_fired
);
__attribute__((visibility("hidden")))
extern bool sm_swp_suppress_should_suppress_scroll(
    SmScrollSuppressor *s,
    double at,
    SmScrollEvent ev
);

/* Synchronous touch filter, fire, Space-slide, and scrub mirrors (`swipes/trackers.m`). */
__attribute__((visibility("hidden")))
extern void sm_swp_filter_reset(SmTouchFilter *f);
__attribute__((visibility("hidden")))
extern bool sm_swp_filter_are_all_new(const SmTouchFilter *f, const uint64_t *ids, size_t id_count);
__attribute__((visibility("hidden")))
extern bool sm_swp_filter_accept(
    SmTouchFilter *f,
    double at,
    size_t count,
    size_t began,
    bool lifted,
    const uint64_t *ids,
    size_t id_count,
    double stale_limit,
    bool *out_restart
);
__attribute__((visibility("hidden")))
extern void sm_swp_fire_reset(SmFireTracker *t);
__attribute__((visibility("hidden")))
extern uint8_t sm_swp_fire_frame(SmFireTracker *t, double at, const SmTouchPt *pts, size_t count);
__attribute__((visibility("hidden")))
extern void sm_swp_space_slide_reset(SmSpaceSlide *s);
__attribute__((visibility("hidden")))
extern bool sm_swp_space_slide_frame(SmSpaceSlide *s, const SmTouchPt *pts, size_t count);
__attribute__((visibility("hidden")))
extern void sm_swp_scrub_reset(SmScrubTracker *t);
__attribute__((visibility("hidden")))
extern void sm_swp_scrub_cancel(SmScrubTracker *t);
__attribute__((visibility("hidden")))
extern bool sm_swp_scrub_frame(
    SmScrubTracker *t,
    uint8_t expected_fingers,
    double at,
    const SmTouchPt *pts,
    size_t count,
    bool lifted,
    bool *out_released,
    bool *out_cancelled
);

/* CGEvent scroll extraction and AppKit touch collection (`swipes/touches.m`). */
__attribute__((visibility("hidden")))
extern SmScrollEvent sm_swp_scroll_event_from_cg(CGEventRef event);
__attribute__((visibility("hidden")))
extern NSSet<NSTouch *> *sm_swp_event_touches(
    NSEvent *ns_event,
    bool *out_ok,
    bool *out_threw
);
__attribute__((visibility("hidden")))
extern bool sm_swp_collect_touches(NSSet<NSTouch *> *touches, SmCollectedTouches *out);
