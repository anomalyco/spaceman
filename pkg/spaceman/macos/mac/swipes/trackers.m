/* Minimal synchronous `TouchFilter`, `FireTracker`, `SpaceSlide`, and `ScrubTracker`
 * C mirrors feeding the live `ScrollSuppressor`, plus their hidden parity test hooks.
 */
#include "swipes/swipes_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 2. Minimal live TouchFilter + fire-bit mirror (feeds C ScrollSuppressor)  */
/* ========================================================================= */

__attribute__((visibility("hidden")))
void sm_swp_filter_reset(SmTouchFilter *f) {
    memset(f, 0, sizeof(*f));
}

__attribute__((visibility("hidden")))
bool sm_swp_filter_are_all_new(const SmTouchFilter *f, const uint64_t *ids, size_t id_count) {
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
__attribute__((visibility("hidden")))
bool sm_swp_filter_accept(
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
    bool all_new = sm_swp_filter_are_all_new(f, ids, clamped_ids);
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

__attribute__((visibility("hidden")))
void sm_swp_fire_reset(SmFireTracker *t) {
    t->state = SM_FIRE_READY;
    t->fingers = 0u;
    t->start_x = 0.0;
    t->start_y = 0.0;
    t->has_last = false;
    t->last_at = 0.0;
}

/* Returns the finger count (3 or 4) that just crossed `threshold`, else 0. */
__attribute__((visibility("hidden")))
uint8_t sm_swp_fire_frame(SmFireTracker *t, double at, const SmTouchPt *pts, size_t count) {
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
    uint8_t fingers = sm_swp_fingers_of(count);
    if (fingers == 0u) {
        t->state = SM_FIRE_READY;
        return 0u;
    }
    SmTouchPt c = sm_swp_centroid(pts, count);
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

__attribute__((visibility("hidden")))
void sm_swp_space_slide_reset(SmSpaceSlide *s) {
    s->has_anchor = false;
    s->count = 0u;
    s->start_x = 0.0;
    s->start_y = 0.0;
}

__attribute__((visibility("hidden")))
bool sm_swp_space_slide_frame(SmSpaceSlide *s, const SmTouchPt *pts, size_t count) {
    if (count != 3u && count != 4u) {
        sm_swp_space_slide_reset(s);
        return false;
    }
    SmTouchPt c = sm_swp_centroid(pts, count);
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

__attribute__((visibility("hidden")))
void sm_swp_scrub_reset(SmScrubTracker *t) {
    t->state = SM_SCRUB_READY;
    t->start_x = 0.0;
    t->start_y = 0.0;
    t->has_last = false;
    t->last_at = 0.0;
}

__attribute__((visibility("hidden")))
void sm_swp_scrub_cancel(SmScrubTracker *t) {
    t->state = (t->state == SM_SCRUB_ACTIVE) ? SM_SCRUB_SPENT : SM_SCRUB_READY;
}

/* Returns true if a horizontal scrub is actively engaged after this frame. */
__attribute__((visibility("hidden")))
bool sm_swp_scrub_frame(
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
    uint8_t fingers = sm_swp_fingers_of(count);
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

    SmTouchPt c = sm_swp_centroid(pts, count);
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
    sm_swp_filter_reset(&filter);
    uint64_t ids[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_swp_filter_reset(&filter);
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
                bool accepted = sm_swp_filter_accept(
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
                bool all_new = sm_swp_filter_are_all_new(&filter, id_count > 0u ? ids : NULL, id_count);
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
    sm_swp_fire_reset(&tracker);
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
                sm_swp_fire_reset(&tracker);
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
                uint8_t fired = sm_swp_fire_frame(&tracker, at, count > 0u ? pts : NULL, count);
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
    sm_swp_space_slide_reset(&slide);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_swp_space_slide_reset(&slide);
                break;
            case 1u: {
                size_t count = 0u;
                if (!sm_swipe_test_read_pts(&r, pts, &count)) {
                    return SM_ERR_INVALID;
                }
                bool sliding = sm_swp_space_slide_frame(&slide, count > 0u ? pts : NULL, count);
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
    sm_swp_scrub_reset(&tracker);
    SmTouchPt pts[SM_TOUCH_MAX_CONTACTS];
    uint64_t written = 0u;

    for (uint32_t i = 0u; i < op_count; i++) {
        uint8_t tag = 0u;
        if (!sm_read_u8(&r, &tag)) {
            return SM_ERR_INVALID;
        }
        switch (tag) {
            case 0u:
                sm_swp_scrub_reset(&tracker);
                break;
            case 1u:
                sm_swp_scrub_cancel(&tracker);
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
                    sm_swp_scrub_reset(&tracker);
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
                bool active = sm_swp_scrub_frame(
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
