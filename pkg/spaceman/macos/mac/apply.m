/* Window frame writes, mutex-guarded `MANAGED_WINDOWS` AX handle cache,
 * `AXEnhancedUserInterface` guard, parallel per-app `apply_managed` lanes,
 * confirmation predicates, and pointer warping (`pkg/spaceman/macos/mac/apply.m`).
 *
 * Faithful port of oracle `src/macos/apply.rs`, `src/macos/apply/frame.rs`,
 * `src/macos/apply/managed.rs`, and the `confirms_*` helpers in `src/macos.rs`.
 */

#include "internal.h"
#include "spaceman_mac_test.h"

#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define SM_MAX_APPLY_LANES            6u
#define SM_POSITION_CONFIRM_TOLERANCE 64
#define SM_UNANSWERED_NS              ((uint64_t)SM_AX_UNANSWERED_MS * 1000000ull)

__attribute__((visibility("hidden")))
bool sm_observe_window_is_observed(
    SmWindowId id,
    const char *bundle_id,
    bool accessory,
    AXUIElementRef window,
    int64_t layer,
    SmRect output
);

/* ------------------------------------------------------------------------- */
/* Small geometry, timing, and process helpers                               */
/* ------------------------------------------------------------------------- */

static SmAppId sm_win_app(SmWindowId id) {
    return (SmAppId){ .launched_at = id.launched_at, .pid = id.pid, .reserved = 0 };
}

static uint64_t sm_abs_diff_u64(uint64_t a, uint64_t b) {
    return a >= b ? (a - b) : (b - a);
}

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

static bool sm_rect_contains_center(SmRect outer, SmRect inner) {
    int64_t cx = (int64_t)inner.x + (int64_t)inner.width / 2;
    int64_t cy = (int64_t)inner.y + (int64_t)inner.height / 2;
    int64_t left = (int64_t)outer.x;
    int64_t top = (int64_t)outer.y;
    return cx >= left
        && cx < left + (int64_t)outer.width
        && cy >= top
        && cy < top + (int64_t)outer.height;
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

static bool sm_elapsed_unanswered(uint64_t started_ns) {
    uint64_t now_ns = spaceman_mac_now_ns();
    return now_ns >= started_ns && (now_ns - started_ns) >= SM_UNANSWERED_NS;
}

bool sm_unanswered(AXError err, uint64_t started_ns) {
    return err == kAXErrorCannotComplete && sm_elapsed_unanswered(started_ns);
}

static int32_t sm_failed_read(uint64_t started_ns) {
    return sm_elapsed_unanswered(started_ns) ? SM_ATTEMPT_UNANSWERED : SM_ATTEMPT_UNAVAILABLE;
}

static bool sm_mouse_left_down(void) {
    return spaceman_mac_left_mouse_down() != 0u;
}

static bool sm_should_continue(bool interruptible) {
    return !interruptible
        || (spaceman_mac_cancel_get() == 0u && spaceman_mac_stop_requested() == 0u);
}

static uint64_t sm_round_u64(double value) {
    if (isnan(value) || value <= 0.0) {
        return 0;
    }
    double rounded = round(value);
    if (rounded >= 18446744073709551616.0) {
        return UINT64_MAX;
    }
    return (uint64_t)rounded;
}

static bool sm_same_launch(uint64_t observed, uint64_t recorded) {
    return observed == recorded
        || (observed != 0
            && recorded != 0
            && sm_abs_diff_u64(observed, recorded) <= SM_LAUNCH_TOLERANCE_MS);
}

static bool sm_kernel_incarnation_matches(SmAppId app) {
    uint64_t started = 0;
    bool zombie = false;
    if (!sm_proc_start_ms(app.pid, &started, &zombie)) {
        return false;
    }
    return sm_same_launch(started, app.launched_at)
        || (app.launched_at != 0
            && started > app.launched_at
            && (started - app.launched_at) <= SM_KERNEL_START_LAG_MS);
}

static NSRunningApplication *sm_running_app_matching(SmAppId app) {
    if (app.pid <= 0) {
        return nil;
    }
    NSRunningApplication *running =
        [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)app.pid];
    if (running == nil) {
        return nil;
    }
    uint64_t observed = 0;
    NSDate *date = running.launchDate;
    if (date != nil) {
        observed = sm_round_u64(date.timeIntervalSince1970 * 1000.0);
    } else {
        bool zombie = false;
        (void)sm_proc_start_ms(app.pid, &observed, &zombie);
    }
    return sm_same_launch(observed, app.launched_at) ? running : nil;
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

static SmApplyResult sm_make_result(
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
/* Mutex-guarded `ENHANCED_UI_UNSUPPORTED` set and animation guard           */
/* ------------------------------------------------------------------------- */

static pthread_mutex_t g_eui_lock = PTHREAD_MUTEX_INITIALIZER;
static SmAppId *g_eui_apps = NULL;
static size_t g_eui_len = 0;
static size_t g_eui_cap = 0;

static bool sm_eui_is_unsupported(SmAppId app) {
    pthread_mutex_lock(&g_eui_lock);
    bool found = false;
    for (size_t i = 0; i < g_eui_len; i++) {
        if (sm_app_id_equal(g_eui_apps[i], app)) {
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_eui_lock);
    return found;
}

static void sm_eui_mark_unsupported(SmAppId app) {
    pthread_mutex_lock(&g_eui_lock);
    for (size_t i = 0; i < g_eui_len; i++) {
        if (sm_app_id_equal(g_eui_apps[i], app)) {
            pthread_mutex_unlock(&g_eui_lock);
            return;
        }
    }
    if (g_eui_len == g_eui_cap) {
        size_t next = g_eui_cap == 0 ? 16 : g_eui_cap * 2;
        SmAppId *grown = (SmAppId *)realloc(g_eui_apps, next * sizeof(*g_eui_apps));
        if (grown == NULL) {
            pthread_mutex_unlock(&g_eui_lock);
            return;
        }
        g_eui_apps = grown;
        g_eui_cap = next;
    }
    g_eui_apps[g_eui_len++] = app;
    pthread_mutex_unlock(&g_eui_lock);
}

static void sm_eui_remove_app(SmAppId app) {
    pthread_mutex_lock(&g_eui_lock);
    for (size_t i = 0; i < g_eui_len; i++) {
        if (sm_app_id_equal(g_eui_apps[i], app)) {
            g_eui_apps[i] = g_eui_apps[g_eui_len - 1];
            g_eui_len--;
            break;
        }
    }
    pthread_mutex_unlock(&g_eui_lock);
}

/* Returns true if `AXEnhancedUserInterface` was on and toggled off (caller must restore). */
static bool sm_animation_guard_begin(
    SmAppId app,
    AXUIElementRef app_element,
    bool *out_unanswered
) {
    if (out_unanswered != NULL) {
        *out_unanswered = false;
    }
    if (app_element == NULL || sm_eui_is_unsupported(app)) {
        return false;
    }
    uint64_t started = spaceman_mac_now_ns();
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(app_element, CFSTR("AXEnhancedUserInterface"), &err);
    if (raw == NULL) {
        if (err == kAXErrorAttributeUnsupported) {
            sm_eui_mark_unsupported(app);
        } else if (out_unanswered != NULL && sm_unanswered(err, started)) {
            *out_unanswered = true;
        }
        return false;
    }
    bool on = CFGetTypeID(raw) == CFBooleanGetTypeID()
        && CFBooleanGetValue((CFBooleanRef)raw) != 0;
    CFRelease(raw);
    if (on) {
        uint64_t set_started = spaceman_mac_now_ns();
        AXError set_err = AXUIElementSetAttributeValue(
            app_element, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
        if (out_unanswered != NULL && sm_unanswered(set_err, set_started)) {
            *out_unanswered = true;
        }
        /* A client-side CannotComplete/timeout does not cancel an already-sent disable request,
         * so still queue the matching restore in order while skipping subsequent frame writes. */
        return set_err == kAXErrorSuccess || set_err == kAXErrorCannotComplete;
    }
    return false;
}

static void sm_animation_guard_end(AXUIElementRef app_element, bool restore) {
    if (restore && app_element != NULL) {
        (void)AXUIElementSetAttributeValue(
            app_element, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    }
}

/* ------------------------------------------------------------------------- */
/* Mutex-guarded per-app `kAXErrorAPIDisabled` set (`internal.h`, NOT TLS)   */
/* ------------------------------------------------------------------------- */

#define SM_AX_BLOCKED_CAP 64u

static pthread_mutex_t g_ax_blocked_lock = PTHREAD_MUTEX_INITIALIZER;
static SmAppId g_ax_blocked[SM_AX_BLOCKED_CAP];
static size_t g_ax_blocked_len = 0;

static void sm_ax_blocked_remove_locked(SmAppId app) {
    size_t write = 0;
    for (size_t i = 0; i < g_ax_blocked_len; i++) {
        if (!sm_app_id_equal(g_ax_blocked[i], app)) {
            g_ax_blocked[write++] = g_ax_blocked[i];
        }
    }
    g_ax_blocked_len = write;
}

void sm_note_app_ax_status(SmAppId app, AXError err) {
    if (app.pid <= 0) {
        return;
    }
    pthread_mutex_lock(&g_ax_blocked_lock);
    if (err == kAXErrorAPIDisabled) {
        bool present = false;
        size_t write = 0;
        for (size_t i = 0; i < g_ax_blocked_len; i++) {
            if (sm_app_id_equal(g_ax_blocked[i], app)) {
                present = true;
                g_ax_blocked[write++] = g_ax_blocked[i];
            } else if (g_ax_blocked[i].pid != app.pid) {
                g_ax_blocked[write++] = g_ax_blocked[i];
            }
        }
        g_ax_blocked_len = write;
        if (!present) {
            if (g_ax_blocked_len == SM_AX_BLOCKED_CAP) {
                memmove(
                    &g_ax_blocked[0],
                    &g_ax_blocked[1],
                    (SM_AX_BLOCKED_CAP - 1u) * sizeof(g_ax_blocked[0])
                );
                g_ax_blocked_len = SM_AX_BLOCKED_CAP - 1u;
            }
            g_ax_blocked[g_ax_blocked_len++] = app;
        }
    } else {
        sm_ax_blocked_remove_locked(app);
    }
    pthread_mutex_unlock(&g_ax_blocked_lock);
}

void sm_clear_app_ax_blocked(SmAppId app) {
    if (app.pid <= 0) {
        return;
    }
    pthread_mutex_lock(&g_ax_blocked_lock);
    sm_ax_blocked_remove_locked(app);
    pthread_mutex_unlock(&g_ax_blocked_lock);
}

static bool sm_app_ax_blocked_contains(SmAppId app) {
    bool found = false;
    pthread_mutex_lock(&g_ax_blocked_lock);
    for (size_t i = 0; i < g_ax_blocked_len; i++) {
        if (sm_app_id_equal(g_ax_blocked[i], app)) {
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_ax_blocked_lock);
    return found;
}

static void sm_app_ax_blocked_clear_all(void) {
    pthread_mutex_lock(&g_ax_blocked_lock);
    g_ax_blocked_len = 0;
    pthread_mutex_unlock(&g_ax_blocked_lock);
}

static bool sm_is_app_ax_blocked_checked(const SmAppId *app, bool trusted, bool check_incarnation) {
    if (app == NULL || app->pid <= 0) {
        return false;
    }
    if (!trusted) {
        return false;
    }
    if (!sm_app_ax_blocked_contains(*app)) {
        return false;
    }
    if (check_incarnation && !sm_app_incarnation_matches(*app)) {
        sm_clear_app_ax_blocked(*app);
        return false;
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* Mutex-guarded `MANAGED_WINDOWS` AX handle cache (`internal.h`)            */
/* ------------------------------------------------------------------------- */

typedef struct SmManagedEntry {
    SmWindowId id;
    AXUIElementRef window; /* +1 retained */
} SmManagedEntry;

static pthread_mutex_t g_managed_lock = PTHREAD_MUTEX_INITIALIZER;
/* Serializes temporary fast-probe timeout mutations on shared cached handles
 * without holding `g_managed_lock` across AX IPC. Never acquire `g_managed_lock`
 * while holding this lock. */
static pthread_rwlock_t g_managed_timeout_lock = PTHREAD_RWLOCK_INITIALIZER;
static SmManagedEntry *g_managed = NULL;
static size_t g_managed_len = 0;
static size_t g_managed_cap = 0;

void sm_managed_cache_window(SmWindowId id, AXUIElementRef window) {
    if (window == NULL) {
        return;
    }
    AXUIElementRef retained = (AXUIElementRef)CFRetain(window);
    AXUIElementRef replaced = NULL;

    pthread_mutex_lock(&g_managed_lock);
    for (size_t i = 0; i < g_managed_len; i++) {
        if (sm_win_id_equal(g_managed[i].id, id)) {
            replaced = g_managed[i].window;
            g_managed[i].window = retained;
            pthread_mutex_unlock(&g_managed_lock);
            if (replaced != NULL) {
                CFRelease(replaced);
            }
            return;
        }
    }
    if (g_managed_len == g_managed_cap) {
        size_t next = g_managed_cap == 0 ? 32 : g_managed_cap * 2;
        SmManagedEntry *grown =
            (SmManagedEntry *)realloc(g_managed, next * sizeof(*g_managed));
        if (grown == NULL) {
            pthread_mutex_unlock(&g_managed_lock);
            CFRelease(retained);
            return;
        }
        g_managed = grown;
        g_managed_cap = next;
    }
    g_managed[g_managed_len++] = (SmManagedEntry){ .id = id, .window = retained };
    pthread_mutex_unlock(&g_managed_lock);
}

AXUIElementRef sm_managed_copy_window(SmWindowId id) {
    AXUIElementRef found = NULL;
    pthread_mutex_lock(&g_managed_lock);
    for (size_t i = 0; i < g_managed_len; i++) {
        if (sm_win_id_equal(g_managed[i].id, id)) {
            found = (AXUIElementRef)CFRetain(g_managed[i].window);
            break;
        }
    }
    pthread_mutex_unlock(&g_managed_lock);
    return found;
}

static void sm_managed_evict_matching(SmWindowId id, AXUIElementRef expected) {
    AXUIElementRef removed = NULL;
    pthread_mutex_lock(&g_managed_lock);
    for (size_t i = 0; i < g_managed_len; i++) {
        if (sm_win_id_equal(g_managed[i].id, id)) {
            if (expected == NULL || g_managed[i].window == expected) {
                removed = g_managed[i].window;
                g_managed[i] = g_managed[g_managed_len - 1];
                g_managed_len--;
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_managed_lock);
    if (removed != NULL) {
        CFRelease(removed);
    }
}

void sm_managed_evict_window(SmWindowId id) {
    sm_managed_evict_matching(id, NULL);
}

void sm_managed_evict_app(SmAppId app) {
    AXUIElementRef *dropped = NULL;
    size_t dropped_len = 0;

    pthread_mutex_lock(&g_managed_lock);
    if (g_managed_len > 0) {
        dropped = (AXUIElementRef *)malloc(g_managed_len * sizeof(*dropped));
    }
    size_t write = 0;
    for (size_t i = 0; i < g_managed_len; i++) {
        if (sm_app_id_equal(sm_win_app(g_managed[i].id), app)) {
            if (dropped != NULL) {
                dropped[dropped_len++] = g_managed[i].window;
            } else {
                CFRelease(g_managed[i].window);
            }
        } else {
            g_managed[write++] = g_managed[i];
        }
    }
    g_managed_len = write;
    pthread_mutex_unlock(&g_managed_lock);

    for (size_t i = 0; i < dropped_len; i++) {
        CFRelease(dropped[i]);
    }
    free(dropped);
    sm_eui_remove_app(app);
    sm_clear_app_ax_blocked(app);
}

static bool sm_keep_cached_window(
    SmWindowId window,
    SmAppId app,
    const SmWindowId *keep,
    size_t keep_len,
    const uint32_t *server_ids,
    size_t server_ids_len,
    bool server_known
) {
    SmAppId win_app = sm_win_app(window);
    if (sm_app_id_equal(win_app, app)) {
        for (size_t i = 0; i < keep_len; i++) {
            if (sm_win_id_equal(keep[i], window)) {
                return true;
            }
        }
        /* Keep off-Space / native-fullscreen handles while WindowServer still
         * lists the CGWindowID (or when the WindowServer list is unavailable). */
        if (!server_known) {
            return true;
        }
        /* `server_ids` is sorted ascending by `sm_obs_copy_server_window_ids`. */
        size_t lo = 0;
        size_t hi = server_ids_len;
        while (lo < hi) {
            size_t mid = lo + (hi - lo) / 2u;
            uint32_t cur = server_ids[mid];
            if (cur == window.window_id) {
                return true;
            }
            if (cur < window.window_id) {
                lo = mid + 1u;
            } else {
                hi = mid;
            }
        }
        return false;
    }
    return win_app.pid != app.pid || win_app.launched_at > app.launched_at;
}

void sm_managed_prune_app(
    SmAppId app,
    const SmWindowId *keep,
    size_t keep_len,
    const uint32_t *server_ids,
    size_t server_ids_len,
    bool server_known
) {
    AXUIElementRef *dropped = NULL;
    size_t dropped_len = 0;

    pthread_mutex_lock(&g_managed_lock);
    if (g_managed_len > 0) {
        dropped = (AXUIElementRef *)malloc(g_managed_len * sizeof(*dropped));
    }
    size_t write = 0;
    for (size_t i = 0; i < g_managed_len; i++) {
        if (sm_keep_cached_window(
                g_managed[i].id, app, keep, keep_len,
                server_ids, server_ids_len, server_known)) {
            g_managed[write++] = g_managed[i];
        } else if (dropped != NULL) {
            dropped[dropped_len++] = g_managed[i].window;
        } else {
            CFRelease(g_managed[i].window);
        }
    }
    g_managed_len = write;
    pthread_mutex_unlock(&g_managed_lock);

    for (size_t i = 0; i < dropped_len; i++) {
        CFRelease(dropped[i]);
    }
    free(dropped);
}

static bool sm_cached_window_flag(SmWindowId id, CFStringRef attr) {
    AXUIElementRef window = sm_managed_copy_window(id);
    if (window == NULL) {
        return false;
    }
    pthread_rwlock_wrlock(&g_managed_timeout_lock);
    sm_ax_set_timeout(window, SM_AX_TIMEOUT_FAST_SEC);
    bool value = false;
    AXError err = kAXErrorSuccess;
    if (!sm_ax_optional_bool(window, attr, &value, &err)) {
        value = false;
    }
    sm_ax_set_timeout(window, SM_AX_TIMEOUT_DEFAULT_SEC);
    pthread_rwlock_unlock(&g_managed_timeout_lock);
    if (err == kAXErrorInvalidUIElement) {
        sm_managed_evict_matching(id, window);
    }
    CFRelease(window);
    return value;
}

bool sm_managed_window_is_minimized(SmWindowId id) {
    return sm_cached_window_flag(id, CFSTR("AXMinimized"));
}

bool sm_managed_window_is_fullscreen(SmWindowId id) {
    return sm_cached_window_flag(id, CFSTR("AXFullScreen"));
}

bool sm_managed_app_has_fullscreen(SmAppId app) {
    SmWindowId *ids = NULL;
    size_t count = 0;

    pthread_mutex_lock(&g_managed_lock);
    if (g_managed_len > 0) {
        ids = (SmWindowId *)malloc(g_managed_len * sizeof(*ids));
        if (ids != NULL) {
            for (size_t i = 0; i < g_managed_len; i++) {
                if (sm_app_id_equal(sm_win_app(g_managed[i].id), app)) {
                    ids[count++] = g_managed[i].id;
                }
            }
        }
    }
    pthread_mutex_unlock(&g_managed_lock);

    bool any = false;
    for (size_t i = 0; i < count; i++) {
        if (sm_managed_window_is_fullscreen(ids[i])) {
            any = true;
            break;
        }
    }
    free(ids);
    return any;
}

/* ------------------------------------------------------------------------- */
/* Cached-then-fresh window resolution (`with_managed_window_attempt`)       */
/* ------------------------------------------------------------------------- */

typedef enum SmWindowLookup {
    SM_LOOKUP_UNANSWERED = 0,
    SM_LOOKUP_MISSING = 1,
    SM_LOOKUP_FOUND = 2,
} SmWindowLookup;

static int32_t sm_attempt_to_status(int32_t attempt) {
    if (attempt == SM_ATTEMPT_OK) {
        return SM_OK;
    }
    if (attempt == SM_ATTEMPT_GONE) {
        return SM_ERR_GONE;
    }
    return SM_ERR_UNAVAILABLE;
}

static int32_t sm_resolve_managed_window(
    SmWindowId id,
    SmWindowAttemptFn operation,
    void *context,
    SmWindowLookup *out_lookup,
    bool *out_timed_out
) {
    *out_timed_out = false;
    SmAppId app_id = sm_win_app(id);
    if (!sm_app_incarnation_matches(app_id)) {
        sm_managed_evict_app(app_id);
        *out_lookup = SM_LOOKUP_MISSING;
        return SM_ERR_GONE;
    }
    AXUIElementRef app = sm_ax_create_app(id.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app == NULL) {
        *out_lookup = SM_LOOKUP_UNANSWERED;
        return SM_ERR_UNAVAILABLE;
    }

    uint64_t windows_started = spaceman_mac_now_ns();
    AXError err = kAXErrorSuccess;
    CFTypeRef windows_raw = sm_ax_copy_attr(app, CFSTR("AXWindows"), &err);
    sm_note_app_ax_status(app_id, windows_raw != NULL ? kAXErrorSuccess : err);
    if (windows_raw != NULL) {
        if (CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
            CFRelease(windows_raw);
            CFRelease(app);
            *out_lookup = SM_LOOKUP_UNANSWERED;
            return SM_ERR_UNAVAILABLE;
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
            if (sm_ax_get_window(window, &wid) == kAXErrorSuccess && wid == id.window_id) {
                int32_t attempt = operation(window, context);
                if (attempt == SM_ATTEMPT_UNANSWERED) {
                    *out_timed_out = true;
                }
                int32_t status = sm_attempt_to_status(attempt);
                if (status == SM_OK) {
                    sm_managed_cache_window(id, window);
                }
                CFRelease(windows);
                CFRelease(app);
                *out_lookup = SM_LOOKUP_FOUND;
                return status;
            }
        }
        CFRelease(windows);
    } else if (err == kAXErrorInvalidUIElement) {
        CFRelease(app);
        *out_lookup = SM_LOOKUP_MISSING;
        return SM_ERR_GONE;
    } else if (err != kAXErrorNoValue && err != kAXErrorAttributeUnsupported) {
        if (sm_unanswered(err, windows_started)) {
            *out_timed_out = true;
        }
        CFRelease(app);
        *out_lookup = SM_LOOKUP_UNANSWERED;
        return SM_ERR_UNAVAILABLE;
    }

    /* Modal panels (e.g. AppKit `runModalForWindow:`) can appear in `AXFocusedWindow`
     * while omitted from `AXWindows`. */
    uint64_t focused_started = spaceman_mac_now_ns();
    AXError focused_err = kAXErrorSuccess;
    CFTypeRef focused_raw = sm_ax_copy_attr(app, CFSTR("AXFocusedWindow"), &focused_err);
    sm_note_app_ax_status(app_id, focused_raw != NULL ? kAXErrorSuccess : focused_err);
    CFRelease(app);
    if (focused_raw != NULL) {
        if (CFGetTypeID(focused_raw) == AXUIElementGetTypeID()) {
            AXUIElementRef focused = (AXUIElementRef)focused_raw;
            sm_ax_set_timeout(focused, SM_AX_TIMEOUT_DEFAULT_SEC);
            CGWindowID wid = 0;
            if (sm_ax_get_window(focused, &wid) == kAXErrorSuccess && wid == id.window_id) {
                int32_t attempt = operation(focused, context);
                if (attempt == SM_ATTEMPT_UNANSWERED) {
                    *out_timed_out = true;
                }
                int32_t status = sm_attempt_to_status(attempt);
                if (status == SM_OK) {
                    sm_managed_cache_window(id, focused);
                }
                CFRelease(focused_raw);
                *out_lookup = SM_LOOKUP_FOUND;
                return status;
            }
        }
        CFRelease(focused_raw);
    } else {
        SmRect tmp_rect;
        int64_t tmp_layer = 0;
        bool focused_timed_out = sm_unanswered(focused_err, focused_started);
        if (focused_err == kAXErrorAPIDisabled
            || focused_timed_out
            || (sm_is_transient_ax_error(focused_err)
                && spaceman_mac_modal_window_frame(&id, &tmp_rect, &tmp_layer) == SM_OK)) {
            if (focused_timed_out) {
                *out_timed_out = true;
            }
            *out_lookup = SM_LOOKUP_UNANSWERED;
            return SM_ERR_UNAVAILABLE;
        }
    }

    *out_lookup = SM_LOOKUP_MISSING;
    return SM_ERR_GONE;
}

__attribute__((visibility("hidden")))
int32_t sm_with_managed_window_attempt(
    SmWindowId id,
    SmWindowAttemptFn operation,
    void *context,
    bool *out_unanswered
) {
    if (out_unanswered != NULL) {
        *out_unanswered = false;
    }
    AXUIElementRef cached = sm_managed_copy_window(id);
    bool had_cached = cached != NULL;
    if (cached != NULL) {
        pthread_rwlock_rdlock(&g_managed_timeout_lock);
        int32_t attempt = operation(cached, context);
        pthread_rwlock_unlock(&g_managed_timeout_lock);
        if (attempt == SM_ATTEMPT_GONE) {
            sm_managed_evict_matching(id, cached);
            had_cached = false;
        }
        CFRelease(cached);
        if (attempt == SM_ATTEMPT_OK) {
            sm_note_app_ax_status(sm_win_app(id), kAXErrorSuccess);
            return SM_OK;
        }
        /* Keep cached handle on Unanswered without probing AXWindows again (#722, #899). */
        if (attempt == SM_ATTEMPT_UNANSWERED) {
            sm_clear_app_ax_blocked(sm_win_app(id));
            if (out_unanswered != NULL) {
                *out_unanswered = true;
            }
            return SM_ERR_UNAVAILABLE;
        }
    }
    SmWindowLookup lookup = SM_LOOKUP_MISSING;
    bool timed_out = false;
    int32_t status = sm_resolve_managed_window(id, operation, context, &lookup, &timed_out);
    if (timed_out && out_unanswered != NULL) {
        *out_unanswered = true;
    }
    if (had_cached && lookup != SM_LOOKUP_UNANSWERED && !timed_out && status != SM_OK) {
        sm_managed_evict_window(id);
    }
    return status;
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

static SmApplyResult sm_apply_element(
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
    SmAxFrameContext state = { sm_win_app(id), window, target };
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
        return sm_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    if (has_before && sm_rect_approx_eq(before, target, tolerance)) {
        return sm_make_result(id, target, true, before, SM_OUTCOME_APPLIED);
    }

    bool has_actual = false;
    SmRect actual = zero;
    SmFrameWrite write = sm_apply_frame_with(
        has_before, before, target, output, tolerance, &ops, &has_actual, &actual);
    if (write.unanswered) {
        if (out_unanswered != NULL) {
            *out_unanswered = true;
        }
        return sm_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    uint32_t outcome = sm_frame_outcome(write, target, has_actual, actual, tolerance);
    return sm_make_result(id, target, has_actual, actual, outcome);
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
    SmAppId app_id = sm_win_app(args->id);
    AXUIElementRef app = sm_ax_create_app(args->id.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    bool eui_unanswered = false;
    bool restore_eui = sm_animation_guard_begin(app_id, app, &eui_unanswered);
    if (eui_unanswered) {
        sm_animation_guard_end(app, restore_eui);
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

    sm_animation_guard_end(app, restore_eui);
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
/* `apply_while` (`observed_only != 0`)                                      */
/* ------------------------------------------------------------------------- */

typedef struct SmOnscreenEntry {
    int32_t pid;
    uint32_t window_id;
    int64_t layer;
} SmOnscreenEntry;

static bool sm_dict_i64_local(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    const void *raw = CFDictionaryGetValue(dict, key);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFNumberGetTypeID()) {
        return false;
    }
    return CFNumberGetValue((CFNumberRef)raw, kCFNumberSInt64Type, out) != 0;
}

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
        if (!sm_dict_i64_local(dict, kCGWindowLayer, &layer)
            || !sm_dict_i64_local(dict, kCGWindowNumber, &wid)
            || !sm_dict_i64_local(dict, kCGWindowOwnerPID, &pid)) {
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
        return sm_make_result(id, target, false, zero, SM_OUTCOME_DEFERRED);
    }
    SmAppId app_id = sm_win_app(id);
    NSRunningApplication *running = sm_running_app_matching(app_id);
    if (running == nil) {
        return sm_make_result(id, target, false, zero, SM_OUTCOME_GONE);
    }
    int64_t layer = 0;
    if (!sm_find_onscreen_layer(onscreen, onscreen_len, id.pid, id.window_id, &layer)) {
        return sm_make_result(id, target, false, zero, SM_OUTCOME_GONE);
    }
    bool accessory = running.activationPolicy == NSApplicationActivationPolicyAccessory;
    NSString *bundle_ns = running.bundleIdentifier;
    const char *bundle_id = (bundle_ns != nil && bundle_ns.UTF8String != NULL)
        ? bundle_ns.UTF8String
        : "unknown";

    AXUIElementRef app = sm_ax_create_app(id.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app == NULL) {
        return sm_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
    }
    AXError err = kAXErrorSuccess;
    CFTypeRef windows_raw = sm_ax_copy_attr(app, CFSTR("AXWindows"), &err);
    sm_note_app_ax_status(app_id, windows_raw != NULL ? kAXErrorSuccess : err);
    if (windows_raw == NULL || CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
        if (windows_raw != NULL) {
            CFRelease(windows_raw);
        }
        CFRelease(app);
        return sm_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE);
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
            return sm_make_result(id, target, has_actual, actual, SM_OUTCOME_UNAVAILABLE);
        }
        bool eui_unanswered = false;
        bool restore_eui = sm_animation_guard_begin(app_id, app, &eui_unanswered);
        SmApplyResult result = eui_unanswered
            ? sm_make_result(id, target, false, zero, SM_OUTCOME_UNAVAILABLE)
            : sm_apply_element(
                  id, window, target, options->output, options->frame_tolerance, NULL);
        sm_animation_guard_end(app, restore_eui);
        CFRelease(windows);
        CFRelease(app);
        return result;
    }
    CFRelease(windows);
    CFRelease(app);
    return sm_make_result(id, target, false, zero, SM_OUTCOME_GONE);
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
                sm_make_result(placements[i].window, placements[i].frame, false, zero, outcome);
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
            job->slot_results[idx] = sm_make_result(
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
            job->slot_results[idx] = sm_make_result(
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
            job->slot_results[idx] = sm_make_result(
                job->placements[idx].window, job->placements[idx].frame,
                false, zero, SM_OUTCOME_UNAVAILABLE);
            job->slot_present[idx] = 1u;
        }
        return;
    }

    bool app_unanswered = false;
    bool restore_eui = sm_animation_guard_begin(group->app, app, &app_unanswered);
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
                    sm_make_result(id, target, has_actual, actual, SM_OUTCOME_DEFERRED);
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

    sm_animation_guard_end(app, restore_eui);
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
                job->slot_results[idx] = sm_make_result(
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
        if (groups[g].app.pid == first_app.pid) {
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
                results[i] = sm_make_result(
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
            SmAppId app = sm_win_app(placements[i].window);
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
                sm_evict_group_windows(placements, &groups[g]);
                for (size_t k = 0; k < groups[g].len; k++) {
                    size_t idx = groups[g].indices[k];
                    slot_results[idx] = sm_make_result(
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
        NSRunningApplication *running = sm_running_app_matching(*app);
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
        SmAppId app = sm_win_app(*window);
        NSRunningApplication *running = sm_running_app_matching(app);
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
    SmAppId app = sm_win_app(*window);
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
    return sm_is_app_ax_blocked_checked(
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
/* Pure parity test hooks (`apply.m`)                                        */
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
    return ((uint32_t)plan & 0x3u)
        | (drifted ? (1u << 2) : 0u)
        | (short_arrival ? (1u << 3) : 0u)
        | ((outcome & 0xfu) << 4)
        | (pos_match ? (1u << 8) : 0u);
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

SM_TEST_HOOK int32_t spaceman_mac_test_ax_blocked_set(void) {
    sm_app_ax_blocked_clear_all();
    int32_t failed = 0;

    SmAppId invalid = { .launched_at = 100ull, .pid = 0, .reserved = 0u };
    SmAppId neg = { .launched_at = 100ull, .pid = -5, .reserved = 0u };
    sm_note_app_ax_status(invalid, kAXErrorAPIDisabled);
    sm_note_app_ax_status(neg, kAXErrorAPIDisabled);
    if (sm_is_app_ax_blocked_checked(NULL, true, false)
        || sm_is_app_ax_blocked_checked(&invalid, true, false)
        || sm_is_app_ax_blocked_checked(&neg, true, false)) {
        failed = 1;
        goto done;
    }

    SmAppId a1 = { .launched_at = 1000ull, .pid = 42, .reserved = 0u };
    SmAppId a2 = { .launched_at = 9000ull, .pid = 42, .reserved = 0u };
    SmAppId b = { .launched_at = 2000ull, .pid = 43, .reserved = 0u };

    /* Insert + dedup + trusted gating. */
    sm_note_app_ax_status(a1, kAXErrorAPIDisabled);
    sm_note_app_ax_status(a1, kAXErrorAPIDisabled);
    pthread_mutex_lock(&g_ax_blocked_lock);
    size_t len_after_dedup = g_ax_blocked_len;
    pthread_mutex_unlock(&g_ax_blocked_lock);
    if (len_after_dedup != 1u
        || !sm_is_app_ax_blocked_checked(&a1, true, false)
        || sm_is_app_ax_blocked_checked(&a1, false, false)) {
        failed = 2;
        goto done;
    }

    /* Same-pid new incarnation replaces the stale entry. */
    sm_note_app_ax_status(a2, kAXErrorAPIDisabled);
    pthread_mutex_lock(&g_ax_blocked_lock);
    size_t len_after_replace = g_ax_blocked_len;
    pthread_mutex_unlock(&g_ax_blocked_lock);
    if (len_after_replace != 1u
        || sm_app_ax_blocked_contains(a1)
        || !sm_app_ax_blocked_contains(a2)) {
        failed = 3;
        goto done;
    }

    /* Clear on kAXErrorSuccess and kAXErrorCannotComplete, plus explicit clear. */
    sm_note_app_ax_status(b, kAXErrorAPIDisabled);
    sm_note_app_ax_status(a2, kAXErrorSuccess);
    if (sm_app_ax_blocked_contains(a2) || !sm_app_ax_blocked_contains(b)) {
        failed = 4;
        goto done;
    }
    sm_note_app_ax_status(b, kAXErrorCannotComplete);
    if (sm_app_ax_blocked_contains(b)) {
        failed = 5;
        goto done;
    }
    sm_note_app_ax_status(b, kAXErrorAPIDisabled);
    sm_clear_app_ax_blocked(b);
    if (sm_app_ax_blocked_contains(b)) {
        failed = 6;
        goto done;
    }

    /* Fixed-capacity FIFO eviction at SM_AX_BLOCKED_CAP. */
    for (uint32_t i = 0; i < SM_AX_BLOCKED_CAP + 2u; i++) {
        SmAppId entry = { .launched_at = 5000ull + i, .pid = (int32_t)(1000u + i), .reserved = 0u };
        sm_note_app_ax_status(entry, kAXErrorAPIDisabled);
    }
    SmAppId evicted0 = { .launched_at = 5000ull, .pid = 1000, .reserved = 0u };
    SmAppId evicted1 = { .launched_at = 5001ull, .pid = 1001, .reserved = 0u };
    SmAppId kept_oldest = { .launched_at = 5002ull, .pid = 1002, .reserved = 0u };
    SmAppId kept_newest = {
        .launched_at = 5000ull + SM_AX_BLOCKED_CAP + 1u,
        .pid = (int32_t)(1000u + SM_AX_BLOCKED_CAP + 1u),
        .reserved = 0u,
    };
    pthread_mutex_lock(&g_ax_blocked_lock);
    size_t len_at_cap = g_ax_blocked_len;
    pthread_mutex_unlock(&g_ax_blocked_lock);
    if (len_at_cap != SM_AX_BLOCKED_CAP
        || sm_app_ax_blocked_contains(evicted0)
        || sm_app_ax_blocked_contains(evicted1)
        || !sm_app_ax_blocked_contains(kept_oldest)
        || !sm_app_ax_blocked_contains(kept_newest)) {
        failed = 7;
        goto done;
    }

done:
    sm_app_ax_blocked_clear_all();
    return failed;
}
