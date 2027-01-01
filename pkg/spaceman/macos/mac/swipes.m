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
#include "swipes/swipes_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 3. Live CGEventTap state (main thread only)                               */
/* ========================================================================= */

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
    sm_swp_filter_reset(&g_swipe.filter);
    sm_swp_fire_reset(&g_swipe.fire);
    sm_swp_scrub_reset(&g_swipe.scrub);
    sm_swp_space_slide_reset(&g_swipe.space_slide);
    sm_swp_suppress_reset(&g_swipe.scroll);
    g_swipe.last_seen_reset_gen = g_swipe.scroll.reset_gen;
}

static void sm_swipe_pointer_pressed(double at) {
    sm_swp_suppress_pointer_pressed(&g_swipe.scroll);
    sm_swipe_sync_scroll_reset(at);
    if (g_swipe.touching) {
        g_swipe.suppressed = true;
        g_swipe.sliding_spaces = false;
        sm_swp_space_slide_reset(&g_swipe.space_slide);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        g_swipe.space_gesture_note_due = false;
        sm_swp_fire_reset(&g_swipe.fire);
        sm_swp_scrub_cancel(&g_swipe.scrub);
    } else {
        sm_swp_scrub_reset(&g_swipe.scrub);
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
        sm_swp_space_slide_reset(&g_swipe.space_slide);
        sm_swp_suppress_reset(&g_swipe.scroll);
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
        sm_swp_space_slide_reset(&g_swipe.space_slide);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        if (was_sliding) {
            g_swipe.space_gesture_note_due = true;
        }
        g_swipe.last_touch_count = 0u;
        bool scrub_released = false;
        bool scrub_cancelled = false;
        if (g_swipe.scrub_mode) {
            (void)sm_swp_scrub_frame(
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
            (void)sm_swp_fire_frame(&g_swipe.fire, at, NULL, 0u);
        }
        sm_swp_suppress_on_frame(&g_swipe.scroll, at, NULL, 0u, false);
        sm_swp_suppress_set_scrub_hold(&g_swipe.scroll, false);
        if (scrub_released) {
            sm_swp_suppress_note_scrub_committed(&g_swipe.scroll, at, NULL, 0u);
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
        sm_swp_space_slide_reset(&g_swipe.space_slide);
        sm_swp_suppress_pointer_pressed(&g_swipe.scroll);
        g_swipe.has_last_space_note = false;
        g_swipe.last_space_note = 0.0;
        g_swipe.space_gesture_note_due = false;
        sm_swp_fire_reset(&g_swipe.fire);
        sm_swp_scrub_cancel(&g_swipe.scrub);
        return;
    }
    if (g_swipe.suppressed) {
        sm_swp_suppress_pointer_pressed(&g_swipe.scroll);
        return;
    }
    bool recognized = false;
    bool emitted = false;
    bool scrub_released = false;
    bool scrub_cancelled = false;
    if (g_swipe.scrub_mode) {
        recognized = sm_swp_scrub_frame(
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
        uint8_t fired_fingers = sm_swp_fire_frame(&g_swipe.fire, at, pts, count);
        recognized = (fired_fingers != 0u && fired_fingers == g_swipe.scroll.fingers);
        emitted = (fired_fingers != 0u);
    }
    sm_swp_suppress_on_frame(&g_swipe.scroll, at, pts, count, recognized);
    sm_swp_suppress_set_scrub_hold(&g_swipe.scroll, recognized);
    if (scrub_released) {
        sm_swp_suppress_note_scrub_committed(&g_swipe.scroll, at, pts, count);
        sm_swipe_record_scrub_commit(at);
    } else if (g_swipe.scrub_mode && scrub_cancelled) {
        sm_swp_suppress_reset(&g_swipe.scroll);
    }

    /* Tracked apart from the workspace swipe so macOS desktop slides stay covered (#677). */
    bool slid = sm_swp_space_slide_frame(&g_swipe.space_slide, pts, count);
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

/* Main-run-loop-only latches so an unexpected AppKit touch exception logs at most once per run. */
static bool g_swipe_logged_all_touches_throw = false;
static bool g_swipe_logged_position_throw = false;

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
        if (!g_swipe.suppress_scroll || !sm_swp_suppress_is_armed(&g_swipe.scroll)) {
            return event;
        }
        uint64_t raw_ts = CGEventGetTimestamp(event);
        if (raw_ts == 0ull) {
            return event;
        }
        double at = (double)raw_ts * 1e-9;
        SmScrollEvent scroll = sm_swp_scroll_event_from_cg(event);
        bool drop = sm_swp_suppress_should_suppress_scroll(&g_swipe.scroll, at, scroll);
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
            sm_swp_event_touches(ns_event, &touches_ok, &all_touches_threw);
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
        bool has_trackpad_frame = sm_swp_collect_touches(touches, &collected);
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
        bool all_new = sm_swp_filter_are_all_new(&g_swipe.filter, ids, id_count);
        bool boundary = (count == 0u) || !g_swipe.touching || stale || all_new;
        if (boundary && !live_down) {
            g_swipe.left_button_down = false;
        }
        bool button_down = g_swipe.left_button_down || live_down;

        /* Advance synchronous ScrollSuppressor and SpaceSlide mirrors before emitting to Blood. */
        sm_swp_suppress_note_raw_report(&g_swipe.scroll, count, began, all_new);
        if (g_swipe.scrub_mode
            && g_swipe.scrub.state == SM_SCRUB_ACTIVE
            && count >= 2u
            && (began == count || all_new)
            && sm_swp_fingers_of(count) != g_swipe.scroll.fingers) {
            bool ignored_restart = false;
            sm_swp_scrub_reset(&g_swipe.scrub);
            sm_swp_filter_reset(&g_swipe.filter);
            sm_swp_fire_reset(&g_swipe.fire);
            sm_swp_suppress_reset(&g_swipe.scroll);
            g_swipe.suppressed = false;
            g_swipe.sliding_spaces = false;
            sm_swp_space_slide_reset(&g_swipe.space_slide);
            g_swipe.has_last_space_note = false;
            g_swipe.last_space_note = 0.0;
            g_swipe.space_gesture_note_due = false;
            (void)sm_swp_filter_accept(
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
            if (!sm_swp_filter_accept(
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
                sm_swp_suppress_hold(&g_swipe.scroll, at);
                if (g_swipe.sliding_spaces) {
                    g_swipe.space_gesture_note_due = true;
                }
            } else {
                if (restart) {
                    if (g_swipe.scrub_mode) {
                        sm_swp_scrub_reset(&g_swipe.scrub);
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
            sm_swp_scrub_reset(&g_swipe.scrub);
        }
        sm_swp_suppress_set_fingers(&g_swipe.scroll, config->fingers);
        g_swipe.fire.threshold = threshold;
        if (g_swipe.scrub_mode != want_scrub) {
            g_swipe.scrub_mode = want_scrub;
            sm_swp_fire_reset(&g_swipe.fire);
            sm_swp_scrub_reset(&g_swipe.scrub);
            sm_swp_suppress_reset(&g_swipe.scroll);
        }
        sm_swipe_sync_scroll_reset(0.0);
        return SM_OK;
    }

    sm_swipe_stop();

    CFRunLoopRef main_rl = CFRunLoopGetMain();
    if (main_rl == NULL) {
        return SM_ERR_UNAVAILABLE;
    }

    sm_swp_suppress_init(&g_swipe.scroll, config->fingers);
    g_swipe.last_seen_reset_gen = g_swipe.scroll.reset_gen;
    sm_swp_filter_reset(&g_swipe.filter);
    sm_swp_fire_reset(&g_swipe.fire);
    sm_swp_scrub_reset(&g_swipe.scrub);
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
         * queued partial report cannot call sm_swp_suppress_reset mid-swipe. */
        if (g_swipe.scroll.kind == SM_TOUCH_ACTIVE && at_sec < g_swipe.scroll.active.last_at) {
            return;
        }
        if (g_swipe.scroll.kind == SM_TOUCH_SPENT && at_sec < g_swipe.scroll.spent_last_at) {
            return;
        }
        sm_swp_suppress_hold(&g_swipe.scroll, at_sec);
        sm_swipe_sync_scroll_reset(at_sec);
    } else if (kind == SM_SWIPE_NOTE_SCRUB_COMMIT) {
        /* The tap callback calls sm_swp_suppress_note_scrub_committed synchronously on every scrub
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
            sm_swp_suppress_note_scrub_committed(
                &g_swipe.scroll, at_sec, g_swipe.last_touches, g_swipe.last_touch_count
            );
        } else {
            sm_swp_suppress_note_scrub_committed(&g_swipe.scroll, at_sec, NULL, 0u);
        }
    } else if (kind == SM_SWIPE_NOTE_RESET) {
        sm_swp_suppress_reset(&g_swipe.scroll);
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
