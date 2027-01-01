/* Window frame writes, mutex-guarded `MANAGED_WINDOWS` AX handle cache,
 * `AXEnhancedUserInterface` guard, parallel per-app `apply_managed` lanes,
 * confirmation predicates, and pointer warping (`pkg/spaceman/macos/mac/apply.m`).
 *
 * Faithful port of oracle `src/macos/apply.rs`, `src/macos/apply/frame.rs`,
 * `src/macos/apply/managed.rs`, and the `confirms_*` helpers in `src/macos.rs`.
 */

#include "apply/apply_shared.h"
#include "spaceman_mac_test.h"

#define SM_MAX_APPLY_LANES            6u
#define SM_UNANSWERED_NS              ((uint64_t)SM_AX_UNANSWERED_MS * 1000000ull)

/* ------------------------------------------------------------------------- */
/* Small geometry, timing, and process helpers                               */
/* ------------------------------------------------------------------------- */

__attribute__((visibility("hidden")))
SmAppId sm_apply_win_app(SmWindowId id) {
    return (SmAppId){ .launched_at = id.launched_at, .pid = id.pid, .reserved = 0 };
}

bool sm_elapsed_unanswered(uint64_t started_ns) {
    uint64_t now_ns = spaceman_mac_now_ns();
    return now_ns >= started_ns && (now_ns - started_ns) >= SM_UNANSWERED_NS;
}

bool sm_unanswered(AXError err, uint64_t started_ns) {
    return err == kAXErrorCannotComplete && sm_elapsed_unanswered(started_ns);
}

static bool sm_mouse_left_down(void) {
    return spaceman_mac_left_mouse_down() != 0u;
}

static bool sm_should_continue(bool interruptible) {
    return !interruptible
        || (spaceman_mac_cancel_get() == 0u && spaceman_mac_stop_requested() == 0u);
}

static bool sm_kernel_incarnation_matches(SmAppId app) {
    uint64_t started = 0;
    bool zombie = false;
    return sm_proc_start_ms(app.pid, &started, &zombie)
        && sm_kernel_start_matches_launch(started, app.launched_at);
}

static bool sm_is_non_standard_window_element(AXUIElementRef element) {
    AXError err = kAXErrorSuccess;
    CFTypeRef role_raw = sm_ax_copy_attr(element, CFSTR("AXRole"), &err);
    CFStringRef role = (role_raw != NULL && CFGetTypeID(role_raw) == CFStringGetTypeID())
        ? (CFStringRef)role_raw
        : NULL;
    if (role == NULL) {
        if (role_raw != NULL) {
            CFRelease(role_raw);
        }
        return false;
    }
    if (CFStringCompare(role, CFSTR("AXWindow"), 0) != kCFCompareEqualTo) {
        CFRelease(role_raw);
        return true;
    }
    CFTypeRef sub_raw = sm_ax_copy_attr(element, CFSTR("AXSubrole"), &err);
    CFStringRef subrole = (sub_raw != NULL && CFGetTypeID(sub_raw) == CFStringGetTypeID())
        ? (CFStringRef)sub_raw
        : NULL;
    bool ignore = sm_ax_should_ignore_missing_window_id(role, subrole);
    if (sub_raw != NULL) {
        CFRelease(sub_raw);
    }
    if (role_raw != NULL) {
        CFRelease(role_raw);
    }
    return ignore;
}

__attribute__((visibility("hidden")))
SmApplyResult sm_apply_make_result(
    SmWindowId window,
    SmRect target,
    bool has_actual,
    SmRect actual,
    uint32_t outcome
) {
    SmApplyResult r;
    r.window = window;
    r.target = target;
    r.actual = has_actual ? actual : (SmRect){ 0, 0, 0, 0 };
    r.outcome = outcome;
    r.has_actual = has_actual ? 1u : 0u;
    return r;
}

/* ------------------------------------------------------------------------- */
/* `apply_while` (`observed_only != 0`)                                      */
/* ------------------------------------------------------------------------- */

typedef struct SmOnscreenEntry {
    int32_t pid;
    uint32_t window_id;
    int64_t layer;
} SmOnscreenEntry;

static bool sm_copy_onscreen_entries(SmOnscreenEntry **out_entries, size_t *out_len) {
    *out_entries = NULL;
    *out_len = 0;
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return false;
    }
    CFIndex count = CFArrayGetCount(list);
    SmOnscreenEntry *entries = NULL;
    if (count > 0) {
        entries = (SmOnscreenEntry *)malloc((size_t)count * sizeof(*entries));
        if (entries == NULL) {
            CFRelease(list);
            return false;
        }
    }
    size_t len = 0;
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef dict = (CFDictionaryRef)raw;
        int64_t layer = 0;
        int64_t wid = 0;
        int64_t pid = 0;
        if (!sm_dict_i64(dict, kCGWindowLayer, &layer)
            || !sm_dict_i64(dict, kCGWindowNumber, &wid)
            || !sm_dict_i64(dict, kCGWindowOwnerPID, &pid)) {
            continue;
        }
        if (layer != SM_LAYER_NORMAL && layer != SM_LAYER_FLOATING) {
            continue;
        }
        if (wid < 0 || wid > (int64_t)UINT32_MAX
            || pid < (int64_t)INT32_MIN || pid > (int64_t)INT32_MAX) {
            continue;
        }
        entries[len++] = (SmOnscreenEntry){
            .pid = (int32_t)pid,
            .window_id = (uint32_t)wid,
            .layer = layer,
        };
    }
    CFRelease(list);
    *out_entries = entries;
    *out_len = len;
    return true;
}

static bool sm_find_onscreen_layer(
    const SmOnscreenEntry *entries,
    size_t len,
    int32_t pid,
    uint32_t window_id,
    int64_t *out_layer
) {
    for (size_t i = 0; i < len; i++) {
        if (entries[i].pid == pid && entries[i].window_id == window_id) {
            *out_layer = entries[i].layer;
            return true;
        }
    }
    return false;
}

static SmApplyResult sm_apply_observed_one(
    SmWindowId id,
    SmRect target,
    const SmApplyOptions *options,
    const SmOnscreenEntry *onscreen,
    size_t onscreen_len
) {
    SmRect zero = { 0, 0, 0, 0 };
    if (sm_mouse_left_down()) {
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_DEFERRED);
    }
    SmAppId app_id = sm_apply_win_app(id);
    NSRunningApplication *running = sm_running_app_for_id(app_id);
    if (running == nil) {
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_GONE);
    }
    int64_t layer = 0;
    if (!sm_find_onscreen_layer(onscreen, onscreen_len, id.pid, id.window_id, &layer)) {
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_GONE);
    }
    bool accessory = running.activationPolicy == NSApplicationActivationPolicyAccessory;
    NSString *bundle_ns = running.bundleIdentifier;
    const char *bundle_id = (bundle_ns != nil && bundle_ns.UTF8String != NULL)
        ? bundle_ns.UTF8String
        : "unknown";

    AXUIElementRef app = sm_ax_create_app(id.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app == NULL) {
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    AXError err = kAXErrorSuccess;
    CFTypeRef windows_raw = sm_ax_copy_attr(app, CFSTR("AXWindows"), &err);
    sm_note_app_ax_status(app_id, windows_raw != NULL ? kAXErrorSuccess : err);
    if (windows_raw == NULL || CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
        if (windows_raw != NULL) {
            CFRelease(windows_raw);
        }
        CFRelease(app);
        return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    CFArrayRef windows = (CFArrayRef)windows_raw;
    CFIndex count = CFArrayGetCount(windows);
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(windows, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != AXUIElementGetTypeID()) {
            continue;
        }
        AXUIElementRef window = (AXUIElementRef)raw;
        sm_ax_set_timeout(window, SM_AX_TIMEOUT_DEFAULT_SEC);
        CGWindowID wid = 0;
        if (sm_ax_get_window(window, &wid) != kAXErrorSuccess || wid != id.window_id) {
            continue;
        }
        if (!sm_observe_window_is_observed(
                id, bundle_id, accessory, window, layer, options->output)) {
            SmRect actual = zero;
            bool has_actual = sm_ax_window_frame(window, &actual);
            CFRelease(windows);
            CFRelease(app);
            return sm_apply_make_result(id, target, has_actual, actual, SM_OUTCOME_UNAVAILABLE);
        }
        bool eui_unanswered = false;
        bool restore_eui = sm_apply_animation_guard_begin(app_id, app, &eui_unanswered);
        SmApplyResult result = eui_unanswered
            ? sm_apply_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE)
            : sm_apply_element(
                  id, window, target, options->output, options->frame_tolerance, NULL);
        sm_apply_animation_guard_end(app, restore_eui);
        CFRelease(windows);
        CFRelease(app);
        return result;
    }
    CFRelease(windows);
    CFRelease(app);
    return sm_apply_make_result(id, target, false, zero, SM_OUTCOME_GONE);
}

static int32_t sm_apply_observed_batch(
    const SmPlacement *placements,
    size_t count,
    const SmApplyOptions *options,
    SmApplyResult *results,
    uint64_t *out_count
) {
    bool interruptible = options->cancel_interruptible != 0;
    SmOnscreenEntry *onscreen = NULL;
    size_t onscreen_len = 0;
    bool have_onscreen = sm_copy_onscreen_entries(&onscreen, &onscreen_len);
    size_t written = 0;
    bool cancelled = false;

    if (!have_onscreen) {
        uint32_t outcome = sm_mouse_left_down() ? SM_OUTCOME_DEFERRED : SM_OUTCOME_UNAVAILABLE;
        SmRect zero = { 0, 0, 0, 0 };
        for (size_t i = 0; i < count; i++) {
            if (!sm_should_continue(interruptible)) {
                cancelled = true;
                break;
            }
            results[written++] =
                sm_apply_make_result(placements[i].window, placements[i].frame, false, zero, outcome);
        }
        *out_count = (uint64_t)written;
        return cancelled ? SM_ERR_CANCELLED : SM_OK;
    }

    for (size_t i = 0; i < count; i++) {
        if (!sm_should_continue(interruptible)) {
            cancelled = true;
            break;
        }
        results[written++] = sm_apply_observed_one(
            placements[i].window, placements[i].frame, options, onscreen, onscreen_len);
    }
    free(onscreen);
    *out_count = (uint64_t)written;
    return cancelled ? SM_ERR_CANCELLED : SM_OK;
}

/* ------------------------------------------------------------------------- */
/* Parallel per-app `apply_managed` (`apply/managed.rs`)                     */
/* ------------------------------------------------------------------------- */

typedef struct SmAppGroup {
    SmAppId app;
    size_t *indices;
    size_t len;
    size_t cap;
    bool evict;
} SmAppGroup;

typedef struct SmApplyJob {
    const SmPlacement *placements;
    const SmApplyOptions *options;
    SmApplyResult *slot_results;
    uint8_t *slot_present;
    bool interruptible;
} SmApplyJob;

typedef struct SmLaneArgs {
    const SmApplyJob *job;
    SmAppGroup *live_groups;
    size_t live_count;
    size_t lane_index;
    size_t lane_count;
} SmLaneArgs;

static void sm_apply_group(const SmApplyJob *job, SmAppGroup *group, bool cache_handles) {
    if (!sm_should_continue(job->interruptible)) {
        return;
    }
    SmRect zero = { 0, 0, 0, 0 };
    AXUIElementRef app = sm_ax_create_app(group->app.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app == NULL) {
        for (size_t k = 0; k < group->len; k++) {
            size_t idx = group->indices[k];
            job->slot_results[idx] = sm_apply_make_result(
                job->placements[idx].window, job->placements[idx].frame,
                false, zero, SM_OUTCOME_UNAVAILABLE);
            job->slot_present[idx] = 1u;
        }
        return;
    }

    AXError err = kAXErrorSuccess;
    CFTypeRef windows_raw = sm_ax_copy_attr(app, CFSTR("AXWindows"), &err);
    sm_note_app_ax_status(group->app, windows_raw != NULL ? kAXErrorSuccess : err);
    if (windows_raw == NULL || CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
        if (windows_raw != NULL) {
            CFRelease(windows_raw);
            err = kAXErrorIllegalArgument;
        }
        CFRelease(app);
        group->evict = (err == kAXErrorInvalidUIElement);
        uint32_t outcome = group->evict ? SM_OUTCOME_GONE : SM_OUTCOME_UNAVAILABLE;
        for (size_t k = 0; k < group->len; k++) {
            size_t idx = group->indices[k];
            job->slot_results[idx] = sm_apply_make_result(
                job->placements[idx].window, job->placements[idx].frame, false, zero, outcome);
            job->slot_present[idx] = 1u;
        }
        return;
    }

    uint8_t *handled = (uint8_t *)calloc(group->len, 1);
    if (handled == NULL) {
        CFRelease(windows_raw);
        CFRelease(app);
        for (size_t k = 0; k < group->len; k++) {
            size_t idx = group->indices[k];
            job->slot_results[idx] = sm_apply_make_result(
                job->placements[idx].window, job->placements[idx].frame,
                false, zero, SM_OUTCOME_UNAVAILABLE);
            job->slot_present[idx] = 1u;
        }
        return;
    }

    bool app_unanswered = false;
    bool restore_eui = sm_apply_animation_guard_begin(group->app, app, &app_unanswered);
    CFArrayRef windows = (CFArrayRef)windows_raw;
    CFIndex win_count = CFArrayGetCount(windows);
    size_t remaining = group->len;
    bool lookup_failed = false;
    bool aborted = false;

    for (CFIndex i = 0; i < win_count && remaining > 0 && !aborted && !app_unanswered; i++) {
        const void *raw = CFArrayGetValueAtIndex(windows, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != AXUIElementGetTypeID()) {
            continue;
        }
        AXUIElementRef window = (AXUIElementRef)raw;
        sm_ax_set_timeout(window, SM_AX_TIMEOUT_DEFAULT_SEC);
        CGWindowID wid = 0;
        if (sm_ax_get_window(window, &wid) != kAXErrorSuccess) {
            if (!sm_is_non_standard_window_element(window)) {
                lookup_failed = true;
            }
            continue;
        }
        bool should_cache = false;
        SmWindowId cache_id = { 0, 0, 0 };
        for (size_t k = 0; k < group->len; k++) {
            if (handled[k] != 0) {
                continue;
            }
            size_t idx = group->indices[k];
            SmWindowId id = job->placements[idx].window;
            if (id.window_id != wid) {
                continue;
            }
            if (!sm_should_continue(job->interruptible)) {
                aborted = true;
                break;
            }
            handled[k] = 1u;
            remaining--;
            if (cache_handles) {
                should_cache = true;
                cache_id = id;
            }
            SmRect target = job->placements[idx].frame;
            bool elem_unanswered = false;
            if (job->options->has_dragged != 0 && sm_win_id_equal(job->options->dragged, id)) {
                SmRect actual = zero;
                bool has_actual = sm_ax_window_frame(window, &actual);
                job->slot_results[idx] =
                    sm_apply_make_result(id, target, has_actual, actual, SM_OUTCOME_DEFERRED);
            } else {
                job->slot_results[idx] = sm_apply_element(
                    id, window, target, job->options->output, job->options->frame_tolerance,
                    &elem_unanswered);
            }
            job->slot_present[idx] = 1u;
            if (elem_unanswered) {
                app_unanswered = true;
                break;
            }
        }
        /* Publish only after finishing AX calls on this handle so a concurrent
         * fast-probe in `sm_cached_window_flag` cannot mutate its timeout mid-write. */
        if (should_cache) {
            sm_managed_cache_window(cache_id, window);
        }
    }

    sm_apply_animation_guard_end(app, restore_eui);
    CFRelease(windows);
    CFRelease(app);

    /* Keep cached handles for windows absent from `AXWindows`: they may sit on
     * another macOS Space and still need off-Space rollback parking (#775). */
    if (!aborted && remaining > 0) {
        uint32_t default_outcome =
            (lookup_failed || app_unanswered) ? SM_OUTCOME_UNAVAILABLE : SM_OUTCOME_GONE;
        for (size_t k = 0; k < group->len; k++) {
            if (handled[k] == 0) {
                size_t idx = group->indices[k];
                SmWindowId id = job->placements[idx].window;
                uint32_t outcome = (app_unanswered && job->options->has_dragged != 0
                                    && sm_win_id_equal(job->options->dragged, id))
                    ? SM_OUTCOME_DEFERRED
                    : default_outcome;
                job->slot_results[idx] = sm_apply_make_result(
                    id, job->placements[idx].frame, false, zero, outcome);
                job->slot_present[idx] = 1u;
            }
        }
    }
    free(handled);
}

static void sm_for_each_lane_group(
    size_t lane_index,
    size_t lane_count,
    size_t live_count,
    void (*visit)(void *ctx, size_t group_index),
    void *ctx
) {
    if (lane_count == 0) {
        return;
    }
    for (size_t i = lane_index; i < live_count; i += lane_count) {
        visit(ctx, i);
    }
}

static void sm_apply_lane_group(void *ctx, size_t group_index) {
    const SmLaneArgs *args = (const SmLaneArgs *)ctx;
    sm_apply_group(args->job, &args->live_groups[group_index], false);
}

static void sm_run_lane(const SmLaneArgs *args) {
    @autoreleasepool {
        sm_for_each_lane_group(
            args->lane_index, args->lane_count, args->live_count,
            sm_apply_lane_group, (void *)args);
    }
}

static void *sm_lane_thread_main(void *raw) {
    (void)pthread_setname_np("spaceman-apply");
    sm_run_lane((const SmLaneArgs *)raw);
    return NULL;
}

static void sm_evict_group_windows(const SmPlacement *placements, const SmAppGroup *group) {
    for (size_t k = 0; k < group->len; k++) {
        sm_managed_evict_window(placements[group->indices[k]].window);
    }
}

static void sm_focus_first_groups(
    SmAppGroup *groups,
    size_t group_count,
    bool has_first,
    SmAppId first_app
) {
    if (!has_first || groups == NULL) {
        return;
    }
    for (size_t g = 0; g < group_count; g++) {
        if (sm_app_id_equal(groups[g].app, first_app)) {
            if (g > 0) {
                SmAppGroup first = groups[g];
                memmove(&groups[1], &groups[0], g * sizeof(*groups));
                groups[0] = first;
            }
            break;
        }
    }
}

static size_t sm_lane_count(size_t live_count, size_t max_lanes) {
    if (live_count == 0) {
        return 0;
    }
    size_t capped = live_count < max_lanes ? live_count : max_lanes;
    return capped < 1 ? 1 : capped;
}

static void sm_free_groups(SmAppGroup *groups, size_t count) {
    for (size_t i = 0; i < count; i++) {
        free(groups[i].indices);
    }
    free(groups);
}

int32_t spaceman_mac_apply_managed(
    const SmPlacement *placements,
    uint64_t placements_len,
    const SmApplyOptions *options,
    SmApplyResult *results,
    uint64_t results_cap,
    uint64_t *out_count
) {
    if (out_count == NULL || options == NULL) {
        return SM_ERR_INVALID;
    }
    *out_count = 0;
    if (placements_len == 0) {
        return SM_OK;
    }
    if (placements == NULL || results == NULL) {
        return SM_ERR_INVALID;
    }
    if (results_cap < placements_len) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }

    @autoreleasepool {
        size_t total = (size_t)placements_len;
        if (options->observed_only != 0) {
            return sm_apply_observed_batch(placements, total, options, results, out_count);
        }

        bool interruptible = options->cancel_interruptible != 0;
        size_t active = 0;
        bool cancelled = false;
        while (active < total) {
            if (!sm_should_continue(interruptible)) {
                cancelled = true;
                break;
            }
            active++;
        }
        if (active == 0) {
            return cancelled ? SM_ERR_CANCELLED : SM_OK;
        }

        SmRect zero = { 0, 0, 0, 0 };
        if (sm_mouse_left_down() && options->has_dragged == 0) {
            for (size_t i = 0; i < active; i++) {
                results[i] = sm_apply_make_result(
                    placements[i].window, placements[i].frame, false, zero, SM_OUTCOME_DEFERRED);
            }
            *out_count = (uint64_t)active;
            return cancelled ? SM_ERR_CANCELLED : SM_OK;
        }

        SmAppGroup *groups = (SmAppGroup *)calloc(active, sizeof(*groups));
        SmApplyResult *slot_results = (SmApplyResult *)calloc(active, sizeof(*slot_results));
        uint8_t *slot_present = (uint8_t *)calloc(active, 1);
        if (groups == NULL || slot_results == NULL || slot_present == NULL) {
            free(groups);
            free(slot_results);
            free(slot_present);
            return SM_ERR_FAILED;
        }

        size_t group_count = 0;
        for (size_t i = 0; i < active; i++) {
            SmAppId app = sm_apply_win_app(placements[i].window);
            size_t gi = group_count;
            for (size_t g = 0; g < group_count; g++) {
                if (sm_app_id_equal(groups[g].app, app)) {
                    gi = g;
                    break;
                }
            }
            if (gi == group_count) {
                groups[gi].app = app;
                group_count++;
            }
            if (groups[gi].len == groups[gi].cap) {
                size_t next = groups[gi].cap == 0 ? 4 : groups[gi].cap * 2;
                size_t *grown = (size_t *)realloc(groups[gi].indices, next * sizeof(*grown));
                if (grown == NULL) {
                    sm_free_groups(groups, group_count);
                    free(slot_results);
                    free(slot_present);
                    return SM_ERR_FAILED;
                }
                groups[gi].indices = grown;
                groups[gi].cap = next;
            }
            groups[gi].indices[groups[gi].len++] = i;
        }

        /* Move `first_app`'s group to the front, preserving relative order (#797). */
        sm_focus_first_groups(groups, group_count, options->has_first_app != 0, options->first_app);

        /* Partition live groups to the front; dead incarnations get `Gone` immediately. */
        size_t live_count = 0;
        for (size_t g = 0; g < group_count; g++) {
            if (sm_app_incarnation_matches(groups[g].app)) {
                if (live_count != g) {
                    SmAppGroup tmp = groups[live_count];
                    groups[live_count] = groups[g];
                    groups[g] = tmp;
                }
                live_count++;
            } else {
                sm_managed_evict_app(groups[g].app);
                for (size_t k = 0; k < groups[g].len; k++) {
                    size_t idx = groups[g].indices[k];
                    slot_results[idx] = sm_apply_make_result(
                        placements[idx].window, placements[idx].frame,
                        false, zero, SM_OUTCOME_GONE);
                    slot_present[idx] = 1u;
                }
            }
        }

        SmApplyJob job = {
            .placements = placements,
            .options = options,
            .slot_results = slot_results,
            .slot_present = slot_present,
            .interruptible = interruptible,
        };

        if (live_count == 1) {
            sm_apply_group(&job, &groups[0], true);
        } else if (live_count >= 2) {
            size_t lane_count = sm_lane_count(live_count, SM_MAX_APPLY_LANES);
            SmLaneArgs lane_args[SM_MAX_APPLY_LANES];
            pthread_t threads[SM_MAX_APPLY_LANES];
            bool spawned[SM_MAX_APPLY_LANES];
            for (size_t l = 0; l < lane_count; l++) {
                lane_args[l] = (SmLaneArgs){
                    .job = &job,
                    .live_groups = groups,
                    .live_count = live_count,
                    .lane_index = l,
                    .lane_count = lane_count,
                };
                spawned[l] = pthread_create(&threads[l], NULL, sm_lane_thread_main, &lane_args[l]) == 0;
            }
            for (size_t l = 0; l < lane_count; l++) {
                if (!spawned[l]) {
                    sm_run_lane(&lane_args[l]);
                }
            }
            for (size_t l = 0; l < lane_count; l++) {
                if (spawned[l]) {
                    (void)pthread_join(threads[l], NULL);
                }
            }
        }

        for (size_t g = 0; g < live_count; g++) {
            if (groups[g].evict) {
                sm_evict_group_windows(placements, &groups[g]);
            }
        }

        size_t written = 0;
        for (size_t i = 0; i < active; i++) {
            if (slot_present[i] != 0) {
                results[written++] = slot_results[i];
            } else {
                cancelled = true;
            }
        }

        sm_free_groups(groups, group_count);
        free(slot_results);
        free(slot_present);
        *out_count = (uint64_t)written;
        return cancelled ? SM_ERR_CANCELLED : SM_OK;
    }
}

/* ------------------------------------------------------------------------- */
/* Confirmation predicates & pointer warp                                    */
/* ------------------------------------------------------------------------- */

uint8_t spaceman_mac_confirms_no_windows(const SmAppId *app) {
    if (app == NULL) {
        return 0u;
    }
    @autoreleasepool {
        NSRunningApplication *running = sm_running_app_for_id(*app);
        if (running == nil || running.isHidden) {
            return 0u;
        }
        AXUIElementRef element = AXUIElementCreateApplication((pid_t)app->pid);
        if (element == NULL) {
            return 0u;
        }
        if (AXUIElementSetMessagingTimeout(element, SM_AX_TIMEOUT_FAST_SEC) != kAXErrorSuccess) {
            CFRelease(element);
            return 0u;
        }
        AXError err = kAXErrorSuccess;
        CFTypeRef raw = sm_ax_copy_attr(element, CFSTR("AXWindows"), &err);
        sm_note_app_ax_status(*app, raw != NULL ? kAXErrorSuccess : err);
        CFRelease(element);
        if (raw == NULL) {
            return 0u;
        }
        bool empty = CFGetTypeID(raw) == CFArrayGetTypeID()
            && CFArrayGetCount((CFArrayRef)raw) == 0;
        CFRelease(raw);
        return empty ? 1u : 0u;
    }
}

uint8_t spaceman_mac_confirms_set_aside(const SmWindowId *window) {
    if (window == NULL) {
        return 0u;
    }
    @autoreleasepool {
        SmAppId app = sm_apply_win_app(*window);
        NSRunningApplication *running = sm_running_app_for_id(app);
        if (running != nil) {
            if (running.isHidden || sm_managed_window_is_minimized(*window)) {
                return 1u;
            }
            return 0u;
        }
        /* During a LaunchServices gap (#1014), hidden is unknown; minimized is not. */
        return (sm_kernel_incarnation_matches(app) && sm_managed_window_is_minimized(*window))
            ? 1u
            : 0u;
    }
}

uint8_t spaceman_mac_confirms_native_fullscreen(const SmWindowId *window) {
    if (window == NULL) {
        return 0u;
    }
    SmAppId app = sm_apply_win_app(*window);
    return (sm_app_incarnation_matches(app) && sm_managed_window_is_fullscreen(*window))
        ? 1u
        : 0u;
}

uint8_t spaceman_mac_confirms_app_native_fullscreen(const SmAppId *app) {
    if (app == NULL) {
        return 0u;
    }
    if (!sm_app_incarnation_matches(*app)) {
        return 0u;
    }
    return (sm_observed_app_has_fullscreen(*app) || sm_managed_app_has_fullscreen(*app))
        ? 1u
        : 0u;
}

uint8_t spaceman_mac_is_app_accessibility_blocked(const SmAppId *app) {
    return sm_apply_is_app_ax_blocked_checked(
        app,
        spaceman_mac_accessibility_trusted() != 0u,
        true
    ) ? 1u : 0u;
}

uint8_t spaceman_mac_warp_pointer(const SmPoint *point) {
    if (point == NULL) {
        return 0u;
    }
    if (spaceman_mac_mouse_buttons() != 0) {
        return 0u;
    }
    CGPoint target = CGPointMake((CGFloat)point->x, (CGFloat)point->y);
    bool warped = CGWarpMouseCursorPosition(target) == kCGErrorSuccess;
    (void)CGAssociateMouseAndMouseCursorPosition(1);
    return warped ? 1u : 0u;
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hook (`apply.m`)                                         */
/* ------------------------------------------------------------------------- */

typedef struct SmLaneRecord {
    uint32_t lane_index;
    uint32_t *out_lanes;
    size_t out_lanes_cap;
    size_t written;
} SmLaneRecord;

static void sm_record_lane_group(void *ctx, size_t group_index) {
    SmLaneRecord *rec = (SmLaneRecord *)ctx;
    if (rec->written < rec->out_lanes_cap) {
        rec->out_lanes[rec->written] = (rec->lane_index << 16) | (uint32_t)group_index;
    }
    rec->written++;
}

SM_TEST_HOOK int32_t spaceman_mac_test_managed_order(
    const int32_t *pids,
    uint64_t pids_len,
    int32_t *out_pids,
    uint64_t out_pids_cap,
    uint8_t has_first,
    int32_t first_pid,
    uint32_t app_count,
    uint32_t max_lanes,
    uint32_t *out_lanes,
    uint64_t out_lanes_cap,
    uint32_t *out_lane_count
) {
    if (out_lane_count == NULL
        || (pids_len > 0 && pids == NULL)
        || pids_len > 4096u
        || app_count > 4096u) {
        return SM_ERR_INVALID;
    }
    if (pids_len > out_pids_cap || (uint64_t)app_count > out_lanes_cap) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if ((pids_len > 0 && out_pids == NULL) || (app_count > 0 && out_lanes == NULL)) {
        return SM_ERR_INVALID;
    }
    if (pids_len > 0) {
        SmAppGroup *groups = (SmAppGroup *)calloc((size_t)pids_len, sizeof(*groups));
        if (groups == NULL) {
            return SM_ERR_FAILED;
        }
        for (size_t i = 0; i < (size_t)pids_len; i++) {
            groups[i].app = (SmAppId){ .launched_at = 1ull, .pid = pids[i], .reserved = 0u };
        }
        SmAppId first = { .launched_at = 1ull, .pid = first_pid, .reserved = 0u };
        sm_focus_first_groups(groups, (size_t)pids_len, has_first != 0, first);
        for (size_t i = 0; i < (size_t)pids_len; i++) {
            out_pids[i] = groups[i].app.pid;
        }
        free(groups);
    }
    for (size_t i = 0; i < (size_t)app_count; i++) {
        out_lanes[i] = UINT32_MAX;
    }
    size_t lanes = sm_lane_count((size_t)app_count, (size_t)max_lanes);
    SmLaneRecord rec = { 0u, out_lanes, (size_t)out_lanes_cap, 0u };
    for (size_t l = 0; l < lanes; l++) {
        rec.lane_index = (uint32_t)l;
        sm_for_each_lane_group(l, lanes, (size_t)app_count, sm_record_lane_group, &rec);
    }
    if (rec.written != (size_t)app_count) {
        return SM_ERR_FAILED;
    }
    *out_lane_count = (uint32_t)lanes;
    return (int32_t)SM_MAX_APPLY_LANES;
}
