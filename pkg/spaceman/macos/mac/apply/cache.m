/* Mutex-guarded `ENHANCED_UI_UNSUPPORTED` animation guard, per-app
 * `kAXErrorAPIDisabled` tracking, `MANAGED_WINDOWS` AX handle cache, and
 * cached-then-fresh window resolution (`pkg/spaceman/macos/mac/apply/cache.m`).
 */

#include "apply/apply_shared.h"
#include "spaceman_mac_test.h"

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
__attribute__((visibility("hidden")))
bool sm_apply_animation_guard_begin(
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

__attribute__((visibility("hidden")))
void sm_apply_animation_guard_end(AXUIElementRef app_element, bool restore) {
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

__attribute__((visibility("hidden")))
bool sm_apply_is_app_ax_blocked_checked(const SmAppId *app, bool trusted, bool check_incarnation) {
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
        if (sm_app_id_equal(sm_apply_win_app(g_managed[i].id), app)) {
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
    SmAppId win_app = sm_apply_win_app(window);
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
                if (sm_app_id_equal(sm_apply_win_app(g_managed[i].id), app)) {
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
    SmAppId app_id = sm_apply_win_app(id);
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
            sm_note_app_ax_status(sm_apply_win_app(id), kAXErrorSuccess);
            return SM_OK;
        }
        /* Keep cached handle on Unanswered without probing AXWindows again (#722, #899). */
        if (attempt == SM_ATTEMPT_UNANSWERED) {
            sm_clear_app_ax_blocked(sm_apply_win_app(id));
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
/* Pure parity test hook (`apply/cache.m`)                                   */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_ax_blocked_set(void) {
    sm_app_ax_blocked_clear_all();
    int32_t failed = 0;

    SmAppId invalid = { .launched_at = 100ull, .pid = 0, .reserved = 0u };
    SmAppId neg = { .launched_at = 100ull, .pid = -5, .reserved = 0u };
    sm_note_app_ax_status(invalid, kAXErrorAPIDisabled);
    sm_note_app_ax_status(neg, kAXErrorAPIDisabled);
    if (sm_apply_is_app_ax_blocked_checked(NULL, true, false)
        || sm_apply_is_app_ax_blocked_checked(&invalid, true, false)
        || sm_apply_is_app_ax_blocked_checked(&neg, true, false)) {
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
        || !sm_apply_is_app_ax_blocked_checked(&a1, true, false)
        || sm_apply_is_app_ax_blocked_checked(&a1, false, false)) {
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
