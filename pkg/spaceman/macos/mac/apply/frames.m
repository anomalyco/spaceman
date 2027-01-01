/* Tile frame writing, geometry tolerance checks, and single-window frame
 * reads and writes (`pkg/spaceman/macos/mac/apply/frames.m`).
 *
 * Faithful port of oracle `src/macos/apply/frame.rs` and single-window helpers.
 */

#include "apply/apply_shared.h"
#include "spaceman_mac_test.h"

#define SM_POSITION_CONFIRM_TOLERANCE 64

/* ------------------------------------------------------------------------- */
/* Geometry tolerance and read-status helpers                                */
/* ------------------------------------------------------------------------- */

static uint32_t sm_abs_diff_i32(int32_t a, int32_t b) {
    int64_t diff = (int64_t)a - (int64_t)b;
    if (diff < 0) {
        diff = -diff;
    }
    return (uint32_t)diff;
}

static bool sm_pos_approx_eq(SmRect a, SmRect b, int32_t tolerance) {
    if (tolerance < 0) {
        return false;
    }
    uint32_t tol = (uint32_t)tolerance;
    return sm_abs_diff_i32(a.x, b.x) <= tol && sm_abs_diff_i32(a.y, b.y) <= tol;
}

static bool sm_size_approx_eq(SmRect a, SmRect b, int32_t tolerance) {
    if (tolerance < 0) {
        return false;
    }
    uint32_t tol = (uint32_t)tolerance;
    return sm_abs_diff_i32(a.width, b.width) <= tol && sm_abs_diff_i32(a.height, b.height) <= tol;
}

static bool sm_rect_approx_eq(SmRect a, SmRect b, int32_t tolerance) {
    return sm_pos_approx_eq(a, b, tolerance) && sm_size_approx_eq(a, b, tolerance);
}

static bool sm_rect_fits(SmRect outer, SmRect inner, int32_t tolerance) {
    int64_t outer_right = (int64_t)outer.x + (int64_t)outer.width;
    int64_t outer_bottom = (int64_t)outer.y + (int64_t)outer.height;
    int64_t tol = (int64_t)tolerance;
    return (int64_t)inner.x + tol >= (int64_t)outer.x
        && (int64_t)inner.y + tol >= (int64_t)outer.y
        && (int64_t)inner.x + (int64_t)inner.width <= outer_right + tol
        && (int64_t)inner.y + (int64_t)inner.height <= outer_bottom + tol;
}

static bool sm_position_matches(SmRect actual, SmRect target) {
    return sm_pos_approx_eq(actual, target, SM_POSITION_CONFIRM_TOLERANCE);
}

static bool sm_parked_at(SmRect actual, SmRect target) {
    return sm_abs_diff_i32(actual.x, target.x) <= (uint32_t)SM_POSITION_CONFIRM_TOLERANCE
        && (int64_t)actual.y <= (int64_t)target.y + (int64_t)SM_POSITION_CONFIRM_TOLERANCE;
}

static int32_t sm_failed_read(uint64_t started_ns) {
    return sm_elapsed_unanswered(started_ns) ? SM_ATTEMPT_UNANSWERED : SM_ATTEMPT_UNAVAILABLE;
}

/* ------------------------------------------------------------------------- */
/* Tile frame writing (`apply/frame.rs`)                                     */
/* ------------------------------------------------------------------------- */

typedef enum SmWritePlan {
    SM_PLAN_POSITION_THEN_SIZE = 0,
    SM_PLAN_SIZE_THEN_POSITION = 1,
    SM_PLAN_SIZE_MOVE_SIZE = 2,
} SmWritePlan;

typedef struct SmFrameWrite {
    bool moved;
    bool sized;
    bool unanswered;
} SmFrameWrite;

static SmWritePlan sm_write_plan(
    bool has_before,
    SmRect before,
    SmRect target,
    SmRect output,
    int32_t tolerance
) {
    if (!has_before || !sm_rect_contains_center(output, before)) {
        return SM_PLAN_SIZE_MOVE_SIZE;
    }
    bool grows = target.width >= before.width && target.height >= before.height;
    bool shrinks = target.width <= before.width && target.height <= before.height;
    SmRect moved_old_size = { target.x, target.y, before.width, before.height };
    SmRect shrunk_in_place = { before.x, before.y, target.width, target.height };
    if (grows && sm_rect_fits(output, moved_old_size, tolerance)) {
        return SM_PLAN_POSITION_THEN_SIZE;
    }
    if (shrinks && sm_rect_fits(output, shrunk_in_place, tolerance)) {
        return SM_PLAN_SIZE_THEN_POSITION;
    }
    return SM_PLAN_SIZE_MOVE_SIZE;
}

static bool sm_frame_drifted(bool has_actual, SmRect actual, SmRect target, int32_t tolerance) {
    return has_actual && !sm_pos_approx_eq(actual, target, tolerance);
}

static bool sm_arrived_short(
    bool has_before,
    SmRect before,
    SmRect target,
    bool has_actual,
    SmRect actual,
    SmRect output,
    int32_t tolerance
) {
    if (!has_before || !has_actual) {
        return false;
    }
    if (sm_rect_contains_center(output, before) || !sm_pos_approx_eq(actual, target, tolerance)) {
        return false;
    }
    int64_t tol = (int64_t)tolerance;
    return (int64_t)actual.height + tol < (int64_t)target.height
        || (int64_t)actual.width + tol < (int64_t)target.width;
}

typedef struct SmFrameOps {
    AXError (*set_size)(void *context, bool *out_unanswered);
    AXError (*set_position)(void *context, bool *out_unanswered);
    bool (*read_frame)(void *context, SmRect *out_frame, bool *out_unanswered);
    void *context;
} SmFrameOps;

typedef struct SmAxFrameContext {
    SmAppId app;
    AXUIElementRef window;
    SmRect target;
} SmAxFrameContext;

static AXError sm_ax_frame_set_size(void *raw, bool *out_unanswered) {
    SmAxFrameContext *state = (SmAxFrameContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = sm_ax_set_size(state->window, state->target);
    if (err == kAXErrorAPIDisabled) {
        sm_note_app_ax_status(state->app, kAXErrorAPIDisabled);
    }
    *out_unanswered = sm_unanswered(err, started);
    return err;
}

static AXError sm_ax_frame_set_position(void *raw, bool *out_unanswered) {
    SmAxFrameContext *state = (SmAxFrameContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    AXError err = sm_ax_set_position(state->window, state->target);
    if (err == kAXErrorAPIDisabled) {
        sm_note_app_ax_status(state->app, kAXErrorAPIDisabled);
    }
    *out_unanswered = sm_unanswered(err, started);
    return err;
}

static bool sm_ax_frame_read(void *raw, SmRect *out_frame, bool *out_unanswered) {
    SmAxFrameContext *state = (SmAxFrameContext *)raw;
    uint64_t started = spaceman_mac_now_ns();
    bool ok = sm_ax_window_frame(state->window, out_frame);
    *out_unanswered = !ok && sm_failed_read(started) == SM_ATTEMPT_UNANSWERED;
    return ok;
}

static SmFrameWrite sm_write_frame_with(SmWritePlan plan, const SmFrameOps *ops) {
    SmFrameWrite write = { false, false, false };
    bool unanswered = false;
    AXError err = kAXErrorSuccess;
    switch (plan) {
        case SM_PLAN_POSITION_THEN_SIZE:
            err = ops->set_position(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.moved = err == kAXErrorSuccess;
            err = ops->set_size(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.sized = err == kAXErrorSuccess;
            break;
        case SM_PLAN_SIZE_THEN_POSITION:
            err = ops->set_size(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.sized = err == kAXErrorSuccess;
            err = ops->set_position(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.moved = err == kAXErrorSuccess;
            break;
        case SM_PLAN_SIZE_MOVE_SIZE:
            (void)ops->set_size(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            err = ops->set_position(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.moved = err == kAXErrorSuccess;
            err = ops->set_size(ops->context, &unanswered);
            if (unanswered) {
                write.unanswered = true;
                return write;
            }
            write.sized = err == kAXErrorSuccess;
            break;
    }
    return write;
}

static uint32_t sm_frame_outcome(
    SmFrameWrite write,
    SmRect target,
    bool has_actual,
    SmRect actual,
    int32_t tolerance
) {
    if (!has_actual) {
        return SM_OUTCOME_UNAVAILABLE;
    }
    if (sm_rect_approx_eq(actual, target, tolerance)) {
        return SM_OUTCOME_APPLIED;
    }
    if (write.moved && write.sized) {
        return SM_OUTCOME_CONSTRAINED;
    }
    if (write.moved && sm_pos_approx_eq(actual, target, tolerance)) {
        return SM_OUTCOME_CONSTRAINED;
    }
    return SM_OUTCOME_UNAVAILABLE;
}

static SmFrameWrite sm_apply_frame_with(
    bool has_before,
    SmRect before,
    SmRect target,
    SmRect output,
    int32_t tolerance,
    const SmFrameOps *ops,
    bool *out_has_actual,
    SmRect *out_actual
) {
    SmRect actual = { 0, 0, 0, 0 };
    bool has_actual = false;
    bool unanswered = false;

    SmWritePlan plan = sm_write_plan(has_before, before, target, output, tolerance);
    SmFrameWrite write = sm_write_frame_with(plan, ops);
    if (write.unanswered) {
        *out_has_actual = false;
        *out_actual = actual;
        return write;
    }
    has_actual = ops->read_frame(ops->context, &actual, &unanswered);
    if (unanswered) {
        write.unanswered = true;
        *out_has_actual = false;
        *out_actual = (SmRect){ 0, 0, 0, 0 };
        return write;
    }

    if (plan != SM_PLAN_SIZE_MOVE_SIZE && sm_frame_drifted(has_actual, actual, target, tolerance)) {
        write = sm_write_frame_with(SM_PLAN_SIZE_MOVE_SIZE, ops);
        if (write.unanswered) {
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
        has_actual = ops->read_frame(ops->context, &actual, &unanswered);
        if (unanswered) {
            write.unanswered = true;
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
    }
    if (write.moved && write.sized
        && sm_arrived_short(has_before, before, target, has_actual, actual, output, tolerance)) {
        (void)ops->set_size(ops->context, &unanswered);
        if (unanswered) {
            write.unanswered = true;
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
        has_actual = ops->read_frame(ops->context, &actual, &unanswered);
        if (unanswered) {
            write.unanswered = true;
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
    }
    if (write.moved && sm_frame_drifted(has_actual, actual, target, tolerance)) {
        /* Final position-only write for apps whose trailing resize re-anchors (#705). */
        AXError pos_err = ops->set_position(ops->context, &unanswered);
        if (unanswered) {
            write.unanswered = true;
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
        write.moved = pos_err == kAXErrorSuccess;
        has_actual = ops->read_frame(ops->context, &actual, &unanswered);
        if (unanswered) {
            write.unanswered = true;
            *out_has_actual = false;
            *out_actual = (SmRect){ 0, 0, 0, 0 };
            return write;
        }
    }

    *out_has_actual = has_actual;
    *out_actual = actual;
    return write;
}

__attribute__((visibility("hidden")))
SmApplyResult sm_apply_element(
    SmWindowId id,
    AXUIElementRef window,
    SmRect target,
    SmRect output,
    int32_t tolerance,
    bool *out_unanswered
) {
    if (out_unanswered != NULL) {
        *out_unanswered = false;
    }
    SmRect zero = { 0, 0, 0, 0 };
    SmAxFrameContext state = { sm_apply_win_app(id), window, target };
    SmFrameOps ops = {
        .set_size = sm_ax_frame_set_size,
        .set_position = sm_ax_frame_set_position,
        .read_frame = sm_ax_frame_read,
        .context = &state,
    };
    SmRect before = zero;
    bool unanswered = false;
    bool has_before = ops.read_frame(ops.context, &before, &unanswered);
    if (unanswered) {
        if (out_unanswered != NULL) {
            *out_unanswered = true;
        }
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    if (has_before && sm_rect_approx_eq(before, target, tolerance)) {
        return sm_apply_make_result(id, target, true, before, SM_OUTCOME_APPLIED);
    }

    bool has_actual = false;
    SmRect actual = zero;
    SmFrameWrite write = sm_apply_frame_with(
        has_before, before, target, output, tolerance, &ops, &has_actual, &actual);
    if (write.unanswered) {
        if (out_unanswered != NULL) {
            *out_unanswered = true;
        }
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    uint32_t outcome = sm_frame_outcome(write, target, has_actual, actual, tolerance);
    return sm_apply_make_result(id, target, has_actual, actual, outcome);
}

/* ------------------------------------------------------------------------- */
/* Single-window reads and writes                                            */
/* ------------------------------------------------------------------------- */

static int32_t sm_read_frame_attempt(AXUIElementRef window, void *context) {
    SmRect *out = (SmRect *)context;
    uint64_t started = spaceman_mac_now_ns();
    if (sm_ax_window_frame(window, out)) {
        return SM_ATTEMPT_OK;
    }
    return sm_failed_read(started);
}

int32_t spaceman_mac_window_frame(const SmWindowId *window, SmRect *out_frame) {
    if (window == NULL || out_frame == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        return sm_with_managed_window_attempt(*window, sm_read_frame_attempt, out_frame, NULL);
    }
}

typedef enum SmWriteKind {
    SM_WRITE_SENT = 0,
    SM_WRITE_READ = 1,
    SM_WRITE_UNANSWERED = 2,
} SmWriteKind;

typedef struct SmWriteState {
    SmWriteKind kind;
    AXError err;
    bool has_actual;
    SmRect actual;
} SmWriteState;

typedef struct SmSetFrameContext {
    SmWindowId id;
    SmRect target;
    uint8_t mode;
} SmSetFrameContext;

static SmWriteState sm_send_position(AXUIElementRef window, SmRect target) {
    uint64_t started = spaceman_mac_now_ns();
    AXError err = sm_ax_set_position(window, target);
    if (sm_unanswered(err, started)) {
        return (SmWriteState){ SM_WRITE_UNANSWERED, err, false, { 0, 0, 0, 0 } };
    }
    return (SmWriteState){ SM_WRITE_SENT, err, false, { 0, 0, 0, 0 } };
}

static SmWriteState sm_write_restore(AXUIElementRef window, SmRect target) {
    uint64_t started = spaceman_mac_now_ns();
    AXError err = sm_ax_set_position(window, target);
    if (sm_unanswered(err, started)) {
        return (SmWriteState){ SM_WRITE_UNANSWERED, err, false, { 0, 0, 0, 0 } };
    }
    started = spaceman_mac_now_ns();
    SmRect actual = { 0, 0, 0, 0 };
    if (!sm_ax_window_frame(window, &actual)) {
        if (sm_failed_read(started) == SM_ATTEMPT_UNANSWERED) {
            return (SmWriteState){ SM_WRITE_UNANSWERED, err, false, { 0, 0, 0, 0 } };
        }
        return (SmWriteState){ SM_WRITE_SENT, err, false, { 0, 0, 0, 0 } };
    }
    if (actual.width == target.width && actual.height == target.height) {
        return (SmWriteState){ SM_WRITE_READ, err, true, actual };
    }
    started = spaceman_mac_now_ns();
    AXError size_err = sm_ax_set_size(window, target);
    if (sm_unanswered(size_err, started)) {
        return (SmWriteState){ SM_WRITE_UNANSWERED, size_err, false, { 0, 0, 0, 0 } };
    }
    started = spaceman_mac_now_ns();
    if (!sm_ax_window_frame(window, &actual)) {
        if (sm_failed_read(started) == SM_ATTEMPT_UNANSWERED) {
            return (SmWriteState){ SM_WRITE_UNANSWERED, err, false, { 0, 0, 0, 0 } };
        }
        return (SmWriteState){ SM_WRITE_SENT, err, false, { 0, 0, 0, 0 } };
    }
    if (!sm_pos_approx_eq(actual, target, 1)) {
        return sm_send_position(window, target);
    }
    return (SmWriteState){ SM_WRITE_READ, err, true, actual };
}

static int32_t sm_set_frame_attempt(AXUIElementRef window, void *context) {
    SmSetFrameContext *args = (SmSetFrameContext *)context;
    SmAppId app_id = sm_apply_win_app(args->id);
    AXUIElementRef app = sm_ax_create_app(args->id.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    bool eui_unanswered = false;
    bool restore_eui = sm_apply_animation_guard_begin(app_id, app, &eui_unanswered);
    if (eui_unanswered) {
        sm_apply_animation_guard_end(app, restore_eui);
        if (app != NULL) {
            CFRelease(app);
        }
        return SM_ATTEMPT_UNANSWERED;
    }

    SmWriteState written;
    if (args->mode == SM_FRAME_MODE_RESTORE || args->mode == SM_FRAME_MODE_FLOAT) {
        written = sm_write_restore(window, args->target);
    } else {
        written = sm_send_position(window, args->target);
    }

    sm_apply_animation_guard_end(app, restore_eui);
    if (app != NULL) {
        CFRelease(app);
    }

    if (written.err == kAXErrorAPIDisabled) {
        sm_note_app_ax_status(app_id, kAXErrorAPIDisabled);
        return SM_ATTEMPT_UNAVAILABLE;
    }
    if (written.kind == SM_WRITE_UNANSWERED) {
        return SM_ATTEMPT_UNANSWERED;
    }
    bool has_actual = written.has_actual;
    SmRect actual = written.actual;
    if (written.kind == SM_WRITE_SENT) {
        uint64_t started = spaceman_mac_now_ns();
        has_actual = sm_ax_window_frame(window, &actual);
        if (!has_actual && sm_failed_read(started) == SM_ATTEMPT_UNANSWERED) {
            return SM_ATTEMPT_UNANSWERED;
        }
    }

    bool confirmed = false;
    if (has_actual) {
        confirmed = (args->mode == SM_FRAME_MODE_PARKED)
            ? sm_parked_at(actual, args->target)
            : sm_position_matches(actual, args->target);
    }
    if (confirmed) {
        return SM_ATTEMPT_OK;
    }
    if (written.err == kAXErrorInvalidUIElement) {
        return SM_ATTEMPT_GONE;
    }
    return SM_ATTEMPT_UNAVAILABLE;
}

uint32_t spaceman_mac_set_window_frame(
    const SmWindowId *window,
    const SmRect *target,
    uint8_t mode
) {
    if (window == NULL || target == NULL) {
        return SM_OUTCOME_UNAVAILABLE;
    }
    if (mode != SM_FRAME_MODE_POSITION
        && mode != SM_FRAME_MODE_RESTORE
        && mode != SM_FRAME_MODE_FLOAT
        && mode != SM_FRAME_MODE_PARKED) {
        return SM_OUTCOME_UNAVAILABLE;
    }
    @autoreleasepool {
        SmSetFrameContext args = { .id = *window, .target = *target, .mode = mode };
        int32_t status = sm_with_managed_window_attempt(*window, sm_set_frame_attempt, &args, NULL);
        if (status == SM_OK) {
            return SM_OUTCOME_APPLIED;
        }
        if (status == SM_ERR_GONE) {
            return SM_OUTCOME_GONE;
        }
        return SM_OUTCOME_UNAVAILABLE;
    }
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hooks (`apply/frames.m`)                                 */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK uint32_t spaceman_mac_test_frame_logic(
    const SmRect *before,
    const SmRect *target,
    const SmRect *actual,
    const SmRect *output,
    int32_t tolerance,
    uint8_t flags
) {
    if (before == NULL || target == NULL || actual == NULL || output == NULL) {
        return UINT32_MAX;
    }
    bool has_before = (flags & 1u) != 0;
    bool has_actual = (flags & 2u) != 0;
    SmFrameWrite write = {
        .moved = (flags & 4u) != 0,
        .sized = (flags & 8u) != 0,
        .unanswered = false,
    };
    SmWritePlan plan = sm_write_plan(has_before, *before, *target, *output, tolerance);
    bool drifted = sm_frame_drifted(has_actual, *actual, *target, tolerance);
    bool short_arrival = sm_arrived_short(
        has_before, *before, *target, has_actual, *actual, *output, tolerance);
    uint32_t outcome = sm_frame_outcome(write, *target, has_actual, *actual, tolerance);
    bool pos_match = sm_position_matches(*actual, *target);
    bool parked = sm_parked_at(*actual, *target);
    return ((uint32_t)plan & 0x3u)
        | (drifted ? (1u << 2) : 0u)
        | (short_arrival ? (1u << 3) : 0u)
        | ((outcome & 0xfu) << 4)
        | (pos_match ? (1u << 8) : 0u)
        | (parked ? (1u << 9) : 0u);
}

typedef struct SmMockFrameState {
    SmRect anchor;
    SmRect target;
    SmRect current;
    bool reanchor_on_size;
    uint8_t size_fail_mask;
    uint8_t pos_fail_mask;
    uint32_t size_calls;
    uint32_t pos_calls;
    uint8_t calls[16];
    size_t call_count;
} SmMockFrameState;

static void sm_mock_record_call(SmMockFrameState *state, uint8_t tag) {
    if (state->call_count < sizeof(state->calls)) {
        state->calls[state->call_count++] = tag;
    }
}

static AXError sm_mock_set_size(void *raw, bool *out_unanswered) {
    SmMockFrameState *state = (SmMockFrameState *)raw;
    *out_unanswered = false;
    sm_mock_record_call(state, (uint8_t)'S');
    uint32_t idx = state->size_calls++;
    if (idx < 8u && (state->size_fail_mask & (uint8_t)(1u << idx)) != 0) {
        return kAXErrorCannotComplete;
    }
    if (state->reanchor_on_size) {
        state->current = state->anchor;
    } else {
        state->current.width = state->target.width;
        state->current.height = state->target.height;
    }
    return kAXErrorSuccess;
}

static AXError sm_mock_set_position(void *raw, bool *out_unanswered) {
    SmMockFrameState *state = (SmMockFrameState *)raw;
    *out_unanswered = false;
    sm_mock_record_call(state, (uint8_t)'P');
    uint32_t idx = state->pos_calls++;
    if (idx < 8u && (state->pos_fail_mask & (uint8_t)(1u << idx)) != 0) {
        return kAXErrorCannotComplete;
    }
    state->current.x = state->target.x;
    state->current.y = state->target.y;
    return kAXErrorSuccess;
}

static bool sm_mock_read_frame(void *raw, SmRect *out_frame, bool *out_unanswered) {
    SmMockFrameState *state = (SmMockFrameState *)raw;
    *out_unanswered = false;
    *out_frame = state->current;
    return true;
}

SM_TEST_HOOK int32_t spaceman_mac_test_frame_apply(
    uint8_t mode,
    const SmRect *before,
    const SmRect *target,
    const SmRect *output,
    int32_t tolerance,
    uint8_t size_fail_mask,
    uint8_t pos_fail_mask,
    uint8_t *out_calls,
    uint64_t out_calls_cap,
    SmRect *out_actual,
    uint32_t *out_meta
) {
    if (before == NULL || target == NULL || output == NULL
        || out_actual == NULL || out_meta == NULL || mode > 3u) {
        return SM_ERR_INVALID;
    }
    SmMockFrameState state;
    memset(&state, 0, sizeof(state));
    state.anchor = *before;
    state.target = *target;
    state.current = *before;
    state.reanchor_on_size = (mode == 3u);
    state.size_fail_mask = size_fail_mask;
    state.pos_fail_mask = pos_fail_mask;

    SmFrameOps ops = {
        .set_size = sm_mock_set_size,
        .set_position = sm_mock_set_position,
        .read_frame = sm_mock_read_frame,
        .context = &state,
    };

    SmFrameWrite write = { false, false, false };
    bool has_actual = true;
    SmRect actual = state.current;
    if (mode <= 2u) {
        write = sm_write_frame_with((SmWritePlan)mode, &ops);
        actual = state.current;
    } else {
        write = sm_apply_frame_with(
            true, *before, *target, *output, tolerance, &ops, &has_actual, &actual);
    }
    if ((uint64_t)state.call_count > out_calls_cap) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (state.call_count > 0) {
        if (out_calls == NULL) {
            return SM_ERR_INVALID;
        }
        memcpy(out_calls, state.calls, state.call_count);
    }
    uint32_t outcome = sm_frame_outcome(write, *target, has_actual, actual, tolerance);
    *out_actual = actual;
    *out_meta = (write.moved ? 1u : 0u) | (write.sized ? 2u : 0u) | ((outcome & 0xfu) << 4);
    return (int32_t)state.call_count;
}
