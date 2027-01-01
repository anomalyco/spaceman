/* Accessibility window observation, 16-attribute batched reads, pure window
 * classification, off-screen modal rescue checks, rule probe, and frontmost
 * focus queries (`pkg/spaceman/macos/mac/observe.m`).
 *
 * Faithful port of oracle `src/macos/{observe,classify,window_attributes}.rs`,
 * plus `snapshot_in_output_while`, `focused_window`, `frontmost_application`,
 * `frontmost_focus_is_desktop`, `is_rescuable_offscreen_window`, and
 * `window_rule_probe`.
 *
 * Privacy invariant: `AXTitle` and `AXDocument` stay strictly in memory, are
 * emitted only inside sensitive `SM_WIRE_OBSERVATION` and
 * `SM_WIRE_WINDOW_RULE_PROBE` buffers, are wiped with `memset_s` (`sm_mem_wipe`
 * / `sm_buf_wipe`) after use, and are NEVER logged.
 */

#include "observe/observe_shared.h"

static const char *const kLockScreenBundleId = "com.apple.loginwindow";

static void sm_obs_patch_u8(SmBuf *b, size_t offset, uint8_t value) {
    if (!b->oom && offset < b->len) {
        b->data[offset] = value;
    }
}

/* ------------------------------------------------------------------------- */
/* Mutex-guarded `fullscreen_apps` set (`internal.h`, NOT TLS)               */
/* ------------------------------------------------------------------------- */

static pthread_mutex_t g_fullscreen_lock = PTHREAD_MUTEX_INITIALIZER;
static SmAppId *g_fullscreen_apps = NULL;
static size_t g_fullscreen_len = 0;

static void sm_set_observed_fullscreen_apps(SmAppId *apps, size_t len) {
    pthread_mutex_lock(&g_fullscreen_lock);
    SmAppId *old = g_fullscreen_apps;
    g_fullscreen_apps = apps;
    g_fullscreen_len = len;
    pthread_mutex_unlock(&g_fullscreen_lock);
    free(old);
}

bool sm_observed_app_has_fullscreen(SmAppId app) {
    bool found = false;
    pthread_mutex_lock(&g_fullscreen_lock);
    for (size_t i = 0; i < g_fullscreen_len; i++) {
        if (sm_app_id_equal(g_fullscreen_apps[i], app)) {
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_fullscreen_lock);
    return found;
}

bool sm_is_transient_ax_error(AXError err) {
    return err == kAXErrorCannotComplete || err == kAXErrorAPIDisabled;
}

/* ------------------------------------------------------------------------- */
/* Single-window & per-application observation (`observe.rs`)                */
/* ------------------------------------------------------------------------- */

typedef enum SmWinObsKind {
    SM_WIN_OBS_IGNORED = 0,
    SM_WIN_OBS_FULLSCREEN = 1,
    SM_WIN_OBS_OBSERVED = 2,
    SM_WIN_OBS_FAILED = 3,
} SmWinObsKind;

/* If `out_buf != NULL` and return is `SM_WIN_OBS_OBSERVED`, appends the
 * encoded `ObservedWindow` directly into `out_buf` (must be sensitive). */
static SmWinObsKind sm_observe_window(
    SmWindowId id,
    const char *bundle_id,
    bool regular,
    bool accessory,
    AXUIElementRef window,
    int64_t layer,
    SmRect output,
    SmBuf *out_buf,
    char *reason,
    size_t reason_cap
) {
    if (layer != SM_LAYER_NORMAL) {
        return SM_WIN_OBS_IGNORED;
    }
    SmAppId app_id = { .launched_at = id.launched_at, .pid = id.pid, .reserved = 0 };
    SmWindowAttrs attrs;
    sm_obs_attrs_read(&attrs, window);
    SmSensitiveStr doc;
    sm_obs_sstr_init(&doc);
    SmSensitiveStr title;
    sm_obs_sstr_init(&title);
    SmWinObsKind kind = SM_WIN_OBS_IGNORED;
    char code_buf[32];
    AXError err = kAXErrorSuccess;

    CFTypeRef role_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_ROLE, CFStringGetTypeID(), &err);
    if (role_raw == NULL) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXRole: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }
    if (CFStringCompare((CFStringRef)role_raw, CFSTR("AXWindow"), 0) != kCFCompareEqualTo) {
        if (regular && sm_obs_loggable_ignored_frame(&attrs, output)) {
            SmSensitiveStr role_s;
            sm_obs_sstr_init(&role_s);
            if (sm_obs_cfstr_to_sstr((CFStringRef)role_raw, &role_s)) {
                char safe[SM_MAX_AX_TOKEN_CHARS * 4 + 1];
                char detail[sizeof(safe) + 16];
                sm_obs_sanitize_ax_token(role_s.data != NULL ? role_s.data : "", safe, sizeof(safe));
                snprintf(detail, sizeof(detail), "AXRole=%s", safe);
                sm_obs_log_once(app_id, bundle_id, "ignored", detail);
            }
            sm_obs_sstr_free(&role_s);
        }
        CFRelease(role_raw);
        goto done;
    }
    CFRelease(role_raw);

    SmWindowSubrole subrole = SM_SUBROLE_STANDARD;
    CFTypeRef sub_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_SUBROLE, CFStringGetTypeID(), &err);
    if (sub_raw == NULL) {
        if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) {
            if (regular && sm_obs_loggable_ignored_frame(&attrs, output)) {
                char detail[64];
                snprintf(detail, sizeof(detail), "AXSubrole=%s",
                         sm_ax_status_name(err, code_buf, sizeof(code_buf)));
                sm_obs_log_once(app_id, bundle_id, "ignored", detail);
            }
            goto done;
        }
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXSubrole: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    } else {
        SmSensitiveStr sub_s;
        sm_obs_sstr_init(&sub_s);
        bool ok = sm_obs_cfstr_to_sstr((CFStringRef)sub_raw, &sub_s);
        CFRelease(sub_raw);
        bool parsed = ok && sm_obs_parse_subrole_bytes((const uint8_t *)sub_s.data, sub_s.len, &subrole);
        if (!parsed) {
            if (regular && sm_obs_loggable_ignored_frame(&attrs, output)) {
                char safe[SM_MAX_AX_TOKEN_CHARS * 4 + 1];
                char detail[sizeof(safe) + 16];
                sm_obs_sanitize_ax_token(sub_s.data != NULL ? sub_s.data : "", safe, sizeof(safe));
                snprintf(detail, sizeof(detail), "AXSubrole=%s", safe);
                sm_obs_log_once(app_id, bundle_id, "ignored", detail);
            }
            sm_obs_sstr_free(&sub_s);
            goto done;
        }
        sm_obs_sstr_free(&sub_s);
    }

    bool minimized = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_MINIMIZED, &minimized, &err)) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXMinimized: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }
    if (minimized) {
        goto done;
    }

    bool fullscreen_native = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_FULLSCREEN, &fullscreen_native, &err)) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXFullScreen: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }
    if (fullscreen_native) {
        kind = SM_WIN_OBS_FULLSCREEN;
        goto done;
    }

    bool has_frame = false;
    SmRect frame = { 0, 0, 0, 0 };
    if (!sm_obs_attrs_frame_result(&attrs, &has_frame, &frame, &err)) {
        if (sm_is_transient_ax_error(err)) {
            if (reason != NULL && reason_cap > 0) {
                snprintf(reason, reason_cap, "AX frame: %s",
                         sm_ax_status_name(err, code_buf, sizeof(code_buf)));
            }
            kind = SM_WIN_OBS_FAILED;
            goto done;
        }
        has_frame = false;
    }
    if (has_frame
        && (frame.width < SM_MIN_MANAGEABLE_DIM
            || frame.height < SM_MIN_MANAGEABLE_DIM
            || !sm_rect_contains_center(output, frame))) {
        goto done;
    }

    bool pos_settable = sm_obs_attrs_is_settable(&attrs, CFSTR("AXPosition"), &err);
    if (err != kAXErrorSuccess) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXPosition settable: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }
    if (!pos_settable) {
        if (regular && has_frame) {
            sm_obs_log_once(app_id, bundle_id, "ignored", "AXPosition not settable");
        }
        goto done;
    }

    if (!has_frame) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AX frame was unavailable");
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }

    CFTypeRef doc_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_DOCUMENT, CFStringGetTypeID(), &err);
    if (doc_raw != NULL) {
        (void)sm_obs_cfstr_to_sstr((CFStringRef)doc_raw, &doc);
        CFRelease(doc_raw);
        sm_obs_normalize_document_inplace(&doc);
    }

    bool modal = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_MODAL, &modal, &err)) {
        modal = false;
    }

    SmDialogHint hint = { false, false, false, false };
    CFTypeRef ident_raw =
        sm_obs_attrs_copy_typed(&attrs, SM_ATTR_IDENTIFIER, CFStringGetTypeID(), &err);
    if (ident_raw != NULL) {
        SmSensitiveStr ident;
        sm_obs_sstr_init(&ident);
        if (sm_obs_cfstr_to_sstr((CFStringRef)ident_raw, &ident)) {
            hint.file_panel = sm_obs_is_file_panel_identifier((const uint8_t *)ident.data, ident.len);
        }
        sm_obs_sstr_free(&ident);
        CFRelease(ident_raw);
    }
    CFTypeRef cancel_raw =
        sm_obs_attrs_copy_typed(&attrs, SM_ATTR_CANCEL_BUTTON, AXUIElementGetTypeID(), &err);
    if (cancel_raw != NULL) {
        hint.cancel_button = true;
        CFRelease(cancel_raw);
    }
    CFTypeRef default_raw =
        sm_obs_attrs_copy_typed(&attrs, SM_ATTR_DEFAULT_BUTTON, AXUIElementGetTypeID(), &err);
    if (default_raw != NULL) {
        hint.default_button = true;
        CFRelease(default_raw);
    }
    CFTypeRef title_ui_raw =
        sm_obs_attrs_copy_typed(&attrs, SM_ATTR_TITLE_UI_ELEMENT, AXUIElementGetTypeID(), &err);
    bool has_title_ui = title_ui_raw != NULL;
    if (title_ui_raw != NULL) {
        CFRelease(title_ui_raw);
    }
    hint.browser_popup = sm_obs_is_chromium_popup(
        (const uint8_t *)bundle_id, strlen(bundle_id), has_title_ui,
        doc.present, (const uint8_t *)doc.data, doc.len);

    SmTitleButton close_btn = (subrole == SM_SUBROLE_STANDARD)
        ? sm_obs_present_button(&attrs, SM_ATTR_CLOSE_BUTTON)
        : sm_obs_title_button(&attrs, SM_ATTR_CLOSE_BUTTON);
    SmTitleButton fullscreen_btn = accessory
        ? sm_obs_title_button(&attrs, SM_ATTR_FULLSCREEN_BUTTON)
        : sm_obs_present_button(&attrs, SM_ATTR_FULLSCREEN_BUTTON);
    SmTitleBar bar = {
        .fullscreen = fullscreen_btn,
        .zoom = SM_BTN_ABSENT,
        .close = close_btn,
    };

    if (sm_obs_is_ignored(accessory, subrole, modal, bar, hint)) {
        if (regular) {
            char detail[160];
            snprintf(detail, sizeof(detail),
                     "classified ignored (subrole=%s, modal=%s, close=%s, fullscreen=%s)",
                     sm_obs_subrole_name(subrole),
                     modal ? "true" : "false",
                     sm_obs_button_name(bar.close),
                     sm_obs_button_name(bar.fullscreen));
            sm_obs_log_once(app_id, bundle_id, "ignored", detail);
        }
        goto done;
    }

    if (sm_obs_needs_zoom_button(accessory, subrole, modal, bar, hint)) {
        bar.zoom = sm_obs_title_button(&attrs, SM_ATTR_ZOOM_BUTTON);
    }
    bool dialog = sm_obs_is_dialog(accessory, subrole, modal, bar, hint);
    bool resizable = false;
    if (!dialog) {
        resizable = sm_obs_attrs_is_settable(&attrs, CFSTR("AXSize"), &err);
        if (err != kAXErrorSuccess) {
            if (reason != NULL && reason_cap > 0) {
                snprintf(reason, reason_cap, "AXSize settable: %s",
                         sm_ax_status_name(err, code_buf, sizeof(code_buf)));
            }
            kind = SM_WIN_OBS_FAILED;
            goto done;
        }
    }

    if (out_buf != NULL) {
        CFTypeRef title_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_TITLE, CFStringGetTypeID(), &err);
        if (title_raw != NULL) {
            (void)sm_obs_cfstr_to_sstr((CFStringRef)title_raw, &title);
            CFRelease(title_raw);
        }
        sm_buf_put_win_id(out_buf, id);
        sm_buf_put_rect(out_buf, frame);
        sm_buf_put_u8(out_buf, resizable ? 1u : 0u);
        sm_buf_put_opt_str(out_buf, title.data, title.len, title.present);
        sm_buf_put_opt_str(out_buf, doc.data, doc.len, doc.present);
    }
    kind = SM_WIN_OBS_OBSERVED;

done:
    sm_obs_sstr_free(&title);
    sm_obs_sstr_free(&doc);
    sm_obs_attrs_free(&attrs);
    return kind;
}

__attribute__((visibility("hidden")))
bool sm_observe_window_is_observed(
    SmWindowId id,
    const char *bundle_id,
    bool accessory,
    AXUIElementRef window,
    int64_t layer,
    SmRect output
) {
    return sm_observe_window(
        id, bundle_id, false, accessory, window, layer, output, NULL, NULL, 0
    ) == SM_WIN_OBS_OBSERVED;
}

typedef struct SmObsOnscreen {
    int32_t pid;
    uint32_t window_id;
    int64_t layer;
} SmObsOnscreen;

typedef struct SmObsNonZeroLayer {
    int32_t pid;
    int64_t layer;
} SmObsNonZeroLayer;

static bool sm_obs_dict_is_onscreen(CFDictionaryRef dict) {
    const void *raw = CFDictionaryGetValue(dict, kCGWindowIsOnscreen);
    return raw != NULL
        && CFGetTypeID((CFTypeRef)raw) == CFBooleanGetTypeID()
        && CFBooleanGetValue((CFBooleanRef)raw) != 0;
}

static int sm_cmp_u32(const void *a, const void *b) {
    uint32_t lhs = *(const uint32_t *)a;
    uint32_t rhs = *(const uint32_t *)b;
    return (lhs > rhs) - (lhs < rhs);
}

static int sm_cmp_non_zero_layer(const void *a, const void *b) {
    const SmObsNonZeroLayer *lhs = (const SmObsNonZeroLayer *)a;
    const SmObsNonZeroLayer *rhs = (const SmObsNonZeroLayer *)b;
    if (lhs->pid != rhs->pid) {
        return (lhs->pid > rhs->pid) - (lhs->pid < rhs->pid);
    }
    return (lhs->layer > rhs->layer) - (lhs->layer < rhs->layer);
}

/* Single WindowServer pass producing the on-screen normal/floating window list
 * (in list order, filtered by `kCGWindowIsOnscreen`), sorted distinct `(pid, layer)`
 * entries for visible-alpha `>= SM_MIN_MANAGEABLE_DIM` non-zero-layer windows (#897
 * diagnostic only), and, when at least one on-screen window exists, the
 * ascending-sorted server window ID list. All lists exclude desktop elements. */
static bool sm_obs_copy_window_lists(
    SmObsOnscreen **out_onscreen,
    size_t *out_onscreen_len,
    SmObsNonZeroLayer **out_non_zero,
    size_t *out_non_zero_len,
    uint32_t **out_server_ids,
    size_t *out_server_ids_len,
    bool *out_server_known
) {
    *out_onscreen = NULL;
    *out_onscreen_len = 0;
    *out_non_zero = NULL;
    *out_non_zero_len = 0;
    *out_server_ids = NULL;
    *out_server_ids_len = 0;
    *out_server_known = false;

    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return false;
    }
    CFIndex count = CFArrayGetCount(list);
    SmObsOnscreen *items = NULL;
    SmObsNonZeroLayer *non_zero = NULL;
    size_t non_zero_cap = 0;
    uint32_t *ids = NULL;
    if (count > 0) {
        items = (SmObsOnscreen *)malloc((size_t)count * sizeof(*items));
        if (items == NULL) {
            CFRelease(list);
            return false;
        }
        /* Keep `onscreen` usable with `server_known = false` if `ids` allocation fails. */
        ids = (uint32_t *)malloc((size_t)count * sizeof(*ids));
        /* Diagnostic-only list; cap allocation to `SM_MAX_LOGGED_DIAGNOSTICS` entries. */
        non_zero_cap = (size_t)count < SM_MAX_LOGGED_DIAGNOSTICS
            ? (size_t)count
            : SM_MAX_LOGGED_DIAGNOSTICS;
        non_zero = (SmObsNonZeroLayer *)malloc(non_zero_cap * sizeof(*non_zero));
        if (non_zero == NULL) {
            non_zero_cap = 0;
        }
    }
    size_t onscreen_len = 0;
    size_t non_zero_len = 0;
    size_t ids_len = 0;
    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef dict = (CFDictionaryRef)raw;
        int64_t wid = 0;
        if (!sm_dict_i64(dict, kCGWindowNumber, &wid)) {
            continue;
        }
        if (ids != NULL && wid > 0 && wid <= (int64_t)UINT32_MAX) {
            ids[ids_len++] = (uint32_t)wid;
        }
        if (!sm_obs_dict_is_onscreen(dict)) {
            continue;
        }
        int64_t layer = 0;
        int64_t pid = 0;
        if (!sm_dict_i64(dict, kCGWindowLayer, &layer)
            || !sm_dict_i64(dict, kCGWindowOwnerPID, &pid)) {
            continue;
        }
        if (wid < 0 || wid > (int64_t)UINT32_MAX
            || pid < (int64_t)INT32_MIN || pid > (int64_t)INT32_MAX) {
            continue;
        }
        if (layer == SM_LAYER_NORMAL || layer == SM_LAYER_FLOATING) {
            items[onscreen_len++] = (SmObsOnscreen){
                .pid = (int32_t)pid,
                .window_id = (uint32_t)wid,
                .layer = layer,
            };
        }
        if (layer != SM_LAYER_NORMAL
            && pid > 0
            && !sm_is_own_pid((int32_t)pid)
            && non_zero_len < non_zero_cap
            && sm_is_visible_alpha(sm_ws_alpha(dict))) {
            SmRect bounds = { 0, 0, 0, 0 };
            if (sm_ws_bounds(dict, &bounds)
                && bounds.width >= SM_MIN_MANAGEABLE_DIM
                && bounds.height >= SM_MIN_MANAGEABLE_DIM) {
                bool dup = false;
                for (size_t k = 0; k < non_zero_len; k++) {
                    if (non_zero[k].pid == (int32_t)pid && non_zero[k].layer == layer) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    non_zero[non_zero_len++] = (SmObsNonZeroLayer){
                        .pid = (int32_t)pid,
                        .layer = layer,
                    };
                }
            }
        }
    }
    CFRelease(list);

    *out_onscreen = items;
    *out_onscreen_len = onscreen_len;
    if (non_zero_len > 0u) {
        if (non_zero_len > 1u) {
            qsort(non_zero, non_zero_len, sizeof(*non_zero), sm_cmp_non_zero_layer);
        }
        *out_non_zero = non_zero;
        *out_non_zero_len = non_zero_len;
    } else {
        free(non_zero);
    }
    if (onscreen_len > 0u && ids_len > 0u) {
        if (ids_len > 1u) {
            qsort(ids, ids_len, sizeof(*ids), sm_cmp_u32);
        }
        *out_server_ids = ids;
        *out_server_ids_len = ids_len;
        *out_server_known = true;
    } else {
        free(ids);
    }
    return true;
}

static size_t sm_onscreen_pid_layer0_count(const SmObsOnscreen *items, size_t len, int32_t pid) {
    size_t count = 0;
    for (size_t i = 0; i < len; i++) {
        if (items[i].pid == pid && items[i].layer == SM_LAYER_NORMAL) {
            count++;
        }
    }
    return count;
}

/* Logs once per `(AppInstanceId, layer)` (bounded by `SmObserveDiagLog`'s 256-entry cap) when a
 * `Regular`, non-hidden, non-own, non-`loginwindow` app has no on-screen layer-0 window yet owns
 * a visible-alpha, `>= SM_MIN_MANAGEABLE_DIM` on-screen window on a non-zero layer (#897). */
static void sm_log_non_zero_layer_only_all(
    const SmObsOnscreen *onscreen,
    size_t onscreen_len,
    const SmObsNonZeroLayer *non_zero,
    size_t non_zero_len
) {
    int32_t last_pid = 0;
    bool last_eligible = false;
    SmAppId last_app_id = { 0, 0, 0 };
    NSString *last_bundle = nil;
    for (size_t i = 0; i < non_zero_len; i++) {
        int32_t pid = non_zero[i].pid;
        if (pid != last_pid) {
            last_pid = pid;
            last_eligible = false;
            last_bundle = nil;
            if (pid <= 0 || sm_onscreen_pid_layer0_count(onscreen, onscreen_len, pid) > 0u) {
                continue;
            }
            NSRunningApplication *application =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
            if (application == nil
                || sm_is_own_running_app(application, pid)
                || application.isHidden
                || application.activationPolicy != NSApplicationActivationPolicyRegular) {
                continue;
            }
            NSString *bundle_ns = application.bundleIdentifier;
            const char *utf8 = bundle_ns != nil ? bundle_ns.UTF8String : NULL;
            if (utf8 != NULL && strcmp(utf8, kLockScreenBundleId) == 0) {
                continue;
            }
            last_bundle = (utf8 != NULL && utf8[0] != '\0') ? bundle_ns : @"unknown";
            last_app_id = (SmAppId){
                .launched_at = sm_launch_time_for_app(application, pid),
                .pid = pid,
                .reserved = 0,
            };
            last_eligible = true;
        }
        if (!last_eligible) {
            continue;
        }
        char detail[96];
        snprintf(detail, sizeof(detail),
                 "no on-screen layer-0 window; visible window on layer=%lld",
                 (long long)non_zero[i].layer);
        const char *bundle_id = last_bundle.UTF8String;
        sm_obs_log_once(last_app_id, bundle_id != NULL ? bundle_id : "unknown",
                            "non-zero-layer", detail);
    }
}

static bool sm_onscreen_lookup(
    const SmObsOnscreen *items,
    size_t len,
    int32_t pid,
    uint32_t wid,
    int64_t *out_layer
) {
    for (size_t i = 0; i < len; i++) {
        if (items[i].pid == pid && items[i].window_id == wid) {
            if (out_layer != NULL) {
                *out_layer = items[i].layer;
            }
            return true;
        }
    }
    return false;
}

static void sm_emit_unavailable(SmBuf *out_buf, SmAppId app, const char *reason) {
    sm_buf_put_u8(out_buf, SM_APP_OBS_UNAVAILABLE);
    sm_buf_put_app_id(out_buf, app);
    sm_buf_put_cstr(out_buf, reason);
}

static bool sm_push_app_unique(SmAppId **arr, size_t *len, size_t *cap, SmAppId app) {
    for (size_t i = 0; i < *len; i++) {
        if (sm_app_id_equal((*arr)[i], app)) {
            return true;
        }
    }
    if (*len == *cap) {
        size_t next = *cap == 0 ? 8 : (*cap) * 2;
        SmAppId *grown = (SmAppId *)realloc(*arr, next * sizeof(*grown));
        if (grown == NULL) {
            return false;
        }
        *arr = grown;
        *cap = next;
    }
    (*arr)[(*len)++] = app;
    return true;
}

typedef struct SmObserveAppContext {
    const SmObsOnscreen *onscreen;
    size_t onscreen_len;
    const uint32_t *server_ids;
    size_t server_ids_len;
    bool server_known;
    SmRect output;
    bool screen_locked;
} SmObserveAppContext;

typedef struct SmObserveFullscreenOut {
    SmAppId **apps;
    size_t *len;
    size_t *cap;
} SmObserveFullscreenOut;

static bool sm_observe_application(
    NSRunningApplication *application,
    int32_t pid,
    const SmObserveAppContext *context,
    SmBuf *out_buf,
    const SmObserveFullscreenOut *fullscreen
) {
    if (pid <= 0 || sm_is_own_running_app(application, pid) || application.isHidden) {
        return false;
    }
    SmAppId app_id = {
        .launched_at = sm_launch_time_for_app(application, pid),
        .pid = pid,
        .reserved = 0,
    };
    NSApplicationActivationPolicy policy = application.activationPolicy;
    bool regular = policy == NSApplicationActivationPolicyRegular;
    bool accessory = policy == NSApplicationActivationPolicyAccessory;
    NSString *bundle_ns = application.bundleIdentifier;
    const char *bundle_id = (bundle_ns != nil && bundle_ns.UTF8String != NULL)
        ? bundle_ns.UTF8String
        : "unknown";
    if (strcmp(bundle_id, kLockScreenBundleId) == 0) {
        return false;
    }
    if (context->screen_locked) {
        sm_emit_unavailable(out_buf, app_id, "screen is locked");
        return true;
    }

    char code_buf[32];
    char reason[192];
    AXUIElementRef app_el = sm_ax_create_app(pid, SM_AX_TIMEOUT_DEFAULT_SEC);
    if (app_el == NULL) {
        sm_emit_unavailable(out_buf, app_id, "AXWindows: Failure");
        return true;
    }

    AXError err = kAXErrorSuccess;
    CFTypeRef windows_raw = sm_ax_copy_attr(app_el, CFSTR("AXWindows"), &err);
    sm_note_app_ax_status(app_id, windows_raw != NULL ? kAXErrorSuccess : err);
    if (windows_raw == NULL || CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
        if (windows_raw != NULL) {
            CFRelease(windows_raw);
            err = kAXErrorIllegalArgument;
        }
        CFRelease(app_el);
        snprintf(reason, sizeof(reason), "AXWindows: %s",
                 sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        sm_obs_log_once(app_id, bundle_id, "unavailable", reason);
        sm_emit_unavailable(out_buf, app_id, reason);
        return true;
    }
    CFArrayRef windows = (CFArrayRef)windows_raw;

    AXUIElementRef focused_el = NULL;
    CFTypeRef focused_raw = sm_ax_copy_attr(app_el, CFSTR("AXFocusedWindow"), &err);
    CFRelease(app_el);
    if (focused_raw != NULL) {
        if (CFGetTypeID(focused_raw) != AXUIElementGetTypeID()) {
            CFRelease(focused_raw);
            CFRelease(windows);
            snprintf(reason, sizeof(reason), "AXFocusedWindow: IllegalArgument");
            sm_obs_log_once(app_id, bundle_id, "unavailable", reason);
            sm_emit_unavailable(out_buf, app_id, reason);
            return true;
        }
        focused_el = (AXUIElementRef)focused_raw;
    } else if (err != kAXErrorNoValue && err != kAXErrorAttributeUnsupported) {
        CFRelease(windows);
        snprintf(reason, sizeof(reason), "AXFocusedWindow: %s",
                 sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        sm_obs_log_once(app_id, bundle_id, "unavailable", reason);
        sm_emit_unavailable(out_buf, app_id, reason);
        return true;
    }

    bool has_focused_id = false;
    SmWindowId focused_id = { 0, 0, 0 };
    if (focused_el != NULL) {
        CGWindowID wid = 0;
        if (sm_ax_get_window(focused_el, &wid) == kAXErrorSuccess) {
            has_focused_id = true;
            focused_id = (SmWindowId){
                .launched_at = app_id.launched_at,
                .pid = pid,
                .window_id = wid,
            };
        }
    }

    CFIndex win_count = CFArrayGetCount(windows);
    size_t max_current = (size_t)win_count + (focused_el != NULL ? 1u : 0u);
    SmWindowId *current = max_current > 0
        ? (SmWindowId *)malloc(max_current * sizeof(*current))
        : NULL;
    if (max_current > 0 && current == NULL) {
        if (focused_el != NULL) {
            CFRelease(focused_el);
        }
        CFRelease(windows);
        out_buf->oom = true;
        return false;
    }
    size_t current_len = 0;

    SmBuf win_buf;
    sm_buf_init(&win_buf, true);
    uint32_t observed_count = 0;
    bool focused_listed = false;
    bool defer_cache_focused = false;
    SmWindowId deferred_focused_id = { 0, 0, 0 };
    size_t skipped_without_wid = 0;
    bool matched_onscreen_layer0 = false;
    bool saw_fullscreen = false;
    bool failed = false;

    CFIndex start_idx = focused_el != NULL ? -1 : 0;
    for (CFIndex i = start_idx; i < win_count; i++) {
        AXUIElementRef el = NULL;
        bool listed = (i >= 0);
        if (i < 0) {
            el = focused_el;
        } else {
            const void *raw = CFArrayGetValueAtIndex(windows, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != AXUIElementGetTypeID()) {
                continue;
            }
            el = (AXUIElementRef)raw;
        }
        sm_ax_set_timeout(el, SM_AX_TIMEOUT_DEFAULT_SEC);

        bool have_wid = false;
        AXError wid_err = kAXErrorFailure;
        SmWindowId win_id = { app_id.launched_at, pid, 0 };
        if (!listed && has_focused_id) {
            have_wid = true;
            win_id = focused_id;
        } else {
            CGWindowID wid = 0;
            wid_err = sm_ax_get_window(el, &wid);
            if (wid_err == kAXErrorSuccess) {
                have_wid = true;
                win_id.window_id = wid;
            }
        }
        if (!have_wid) {
            if (sm_obs_check_missing_window_id(el, wid_err, reason, sizeof(reason))) {
                skipped_without_wid++;
                continue;
            }
            failed = true;
            break;
        }

        if (listed && has_focused_id && sm_win_id_equal(focused_id, win_id)) {
            focused_listed = true;
        }
        bool dup = false;
        for (size_t c = 0; c < current_len; c++) {
            if (sm_win_id_equal(current[c], win_id)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            continue;
        }
        current[current_len++] = win_id;

        int64_t layer = 0;
        if (!sm_onscreen_lookup(
                context->onscreen, context->onscreen_len, pid, win_id.window_id, &layer)) {
            continue;
        }
        if (layer == SM_LAYER_NORMAL) {
            matched_onscreen_layer0 = true;
        }

        SmWinObsKind kind = sm_observe_window(
            win_id, bundle_id, regular, accessory, el, layer, context->output,
            &win_buf, reason, sizeof(reason));
        if (kind == SM_WIN_OBS_OBSERVED || kind == SM_WIN_OBS_FULLSCREEN) {
            /* Defer publishing an unlisted focused handle until after sm_ax_copy_sheet_parent
             * finishes touching its timeout, avoiding a race with 50 ms cached probes. */
            if (!listed && el == focused_el) {
                defer_cache_focused = true;
                deferred_focused_id = win_id;
            } else {
                sm_managed_cache_window(win_id, el);
            }
            if (kind == SM_WIN_OBS_OBSERVED) {
                observed_count++;
            } else {
                saw_fullscreen = true;
            }
        } else if (kind == SM_WIN_OBS_FAILED) {
            failed = true;
            break;
        }
    }

    if (failed) {
        sm_buf_free(&win_buf);
        free(current);
        if (focused_el != NULL) {
            CFRelease(focused_el);
        }
        CFRelease(windows);
        sm_obs_log_once(app_id, bundle_id, "unavailable", reason);
        sm_emit_unavailable(out_buf, app_id, reason);
        return true;
    }

    sm_managed_prune_app(
        app_id, current, current_len,
        context->server_ids, context->server_ids_len, context->server_known);
    free(current);

    /* Only a focused element missing from `AXWindows` can be a sheet (#1017). */
    if (!focused_listed && focused_el != NULL) {
        AXUIElementRef parent = sm_ax_copy_sheet_parent(focused_el);
        if (parent != NULL) {
            CGWindowID parent_wid = 0;
            if (sm_ax_get_window(parent, &parent_wid) == kAXErrorSuccess) {
                has_focused_id = true;
                focused_id = (SmWindowId){
                    .launched_at = app_id.launched_at,
                    .pid = pid,
                    .window_id = parent_wid,
                };
            }
            CFRelease(parent);
        }
    }
    if (defer_cache_focused && focused_el != NULL) {
        sm_managed_cache_window(deferred_focused_id, focused_el);
    }
    bool emit_focused = has_focused_id
        && sm_onscreen_lookup(
            context->onscreen, context->onscreen_len, pid, focused_id.window_id, NULL);

    size_t cg_layer0 = sm_onscreen_pid_layer0_count(
        context->onscreen, context->onscreen_len, pid);
    if (regular && observed_count == 0 && !matched_onscreen_layer0 && cg_layer0 > 0u) {
        char detail[160];
        if (win_count == 0 && focused_el == NULL) {
            snprintf(detail, sizeof(detail),
                     "AXWindows empty (0 entries) while CG reports layer-0 window(s)");
        } else if (skipped_without_wid > 0) {
            snprintf(detail, sizeof(detail),
                     "AXWindows had %zu non-standard element(s) without CGWindowID "
                     "while CG reports layer-0 window(s)",
                     skipped_without_wid);
        } else {
            snprintf(detail, sizeof(detail),
                     "AXWindows listed no on-screen CG layer-0 window "
                     "(AXWindows=%ld, cg_layer0=%zu)",
                     (long)win_count, cg_layer0);
        }
        sm_obs_log_once(app_id, bundle_id, "ignored", detail);
    }

    if (focused_el != NULL) {
        CFRelease(focused_el);
    }
    CFRelease(windows);

    if (app_id.launched_at == 0 && observed_count > 0) {
        sm_buf_free(&win_buf);
        const char *msg = "application launch date is unavailable";
        sm_obs_log_once(app_id, bundle_id, "unavailable", msg);
        sm_emit_unavailable(out_buf, app_id, msg);
        return true;
    }

    if (win_buf.oom) {
        sm_buf_free(&win_buf);
        out_buf->oom = true;
        return false;
    }

    if (saw_fullscreen) {
        (void)sm_push_app_unique(fullscreen->apps, fullscreen->len, fullscreen->cap, app_id);
    }

    sm_buf_put_u8(out_buf, SM_APP_OBS_COMPLETE);
    sm_buf_put_app_id(out_buf, app_id);
    sm_buf_put_cstr(out_buf, bundle_id);
    sm_buf_put_u8(out_buf, emit_focused ? 1u : 0u);
    if (emit_focused) {
        sm_buf_put_win_id(out_buf, focused_id);
    }
    sm_buf_put_u32(out_buf, observed_count);
    if (win_buf.len > 0) {
        sm_buf_put_bytes(out_buf, win_buf.data, win_buf.len);
    }
    sm_buf_free(&win_buf);
    return true;
}

static bool sm_pid_list_contains(const int32_t *pids, size_t len, int32_t pid) {
    for (size_t i = 0; i < len; i++) {
        if (pids[i] == pid) {
            return true;
        }
    }
    return false;
}

static int sm_cmp_i32(const void *a, const void *b) {
    int32_t va = *(const int32_t *)a;
    int32_t vb = *(const int32_t *)b;
    return (va > vb) - (va < vb);
}

int32_t spaceman_mac_observe_snapshot(
    uint64_t cycle,
    const SmRect *output,
    uint8_t cancel_interruptible,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (output == NULL || out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    @autoreleasepool {
        if (spaceman_mac_accessibility_trusted() == 0u) {
            return SM_ERR_PERMISSION;
        }
        SmObsOnscreen *onscreen = NULL;
        size_t onscreen_len = 0;
        SmObsNonZeroLayer *non_zero = NULL;
        size_t non_zero_len = 0;
        uint32_t *server_ids = NULL;
        size_t server_ids_len = 0;
        bool server_known = false;
        if (!sm_obs_copy_window_lists(
                &onscreen, &onscreen_len,
                &non_zero, &non_zero_len,
                &server_ids, &server_ids_len, &server_known)) {
            return SM_ERR_UNAVAILABLE;
        }

        SmBuf *buf = sm_pending_begin(true);
        if (buf == NULL) {
            free(server_ids);
            free(non_zero);
            free(onscreen);
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_OBSERVATION);
        sm_buf_put_u64(buf, cycle);
        size_t mouse_offset = buf->len;
        sm_buf_put_u8(buf, 0u);
        size_t count_offset = buf->len;
        sm_buf_put_u32(buf, 0u);

        bool interruptible = cancel_interruptible != 0;
        bool screen_locked = spaceman_mac_screen_locked() != 0u;
        SmAppId *fs_apps = NULL;
        size_t fs_len = 0;
        size_t fs_cap = 0;
        uint32_t app_count = 0;
        bool cancelled = false;

        /* Look up only the distinct PIDs that own on-screen normal/floating windows, in sorted
         * PID order. Scanning `NSWorkspace.runningApplications` from the worker thread triggers
         * synchronous LaunchServices `_fetchDynamicProperties` XPC calls for every background
         * process on the system, and `runningApplicationWithProcessIdentifier:` also sees newly
         * launched apps before `NSWorkspace`'s KVO list updates. */
        if (onscreen_len > 0) {
            int32_t *pids = (int32_t *)malloc(onscreen_len * sizeof(*pids));
            if (pids == NULL) {
                buf->oom = true;
            } else {
                size_t pids_len = 0;
                for (size_t i = 0; i < onscreen_len; i++) {
                    int32_t pid = onscreen[i].pid;
                    if (pid > 0
                        && !sm_is_own_pid(pid)
                        && !sm_pid_list_contains(pids, pids_len, pid)) {
                        pids[pids_len++] = pid;
                    }
                }
                if (pids_len > 1) {
                    qsort(pids, pids_len, sizeof(*pids), sm_cmp_i32);
                }
                const SmObserveAppContext app_context = {
                    .onscreen = onscreen,
                    .onscreen_len = onscreen_len,
                    .server_ids = server_ids,
                    .server_ids_len = server_ids_len,
                    .server_known = server_known,
                    .output = *output,
                    .screen_locked = screen_locked,
                };
                const SmObserveFullscreenOut fs_out = {
                    .apps = &fs_apps,
                    .len = &fs_len,
                    .cap = &fs_cap,
                };
                for (size_t i = 0; i < pids_len; i++) {
                    if (interruptible && spaceman_mac_cancel_get() != 0u) {
                        cancelled = true;
                        break;
                    }
                    int32_t pid = pids[i];
                    NSRunningApplication *application =
                        [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
                    if (application == nil) {
                        continue;
                    }
                    if (sm_observe_application(application, pid, &app_context, buf, &fs_out)) {
                        app_count++;
                    }
                    if (buf->oom) {
                        break;
                    }
                }
                free(pids);
            }
        }
        if (!cancelled && !buf->oom && non_zero_len > 0u) {
            sm_log_non_zero_layer_only_all(onscreen, onscreen_len, non_zero, non_zero_len);
        }
        free(server_ids);
        free(non_zero);
        free(onscreen);

        if (cancelled) {
            free(fs_apps);
            spaceman_mac_discard_pending();
            return SM_ERR_CANCELLED;
        }
        if (buf->oom) {
            free(fs_apps);
            spaceman_mac_discard_pending();
            return SM_ERR_FAILED;
        }

        /* Replace atomically on completed snapshot so cancelled reads keep prior state. */
        sm_set_observed_fullscreen_apps(fs_apps, fs_len);

        uint8_t mouse_down = spaceman_mac_left_mouse_down();
        sm_obs_patch_u8(buf, mouse_offset, mouse_down);
        sm_buf_patch_u32(buf, count_offset, app_count);
        return sm_pending_finish(buf, out, out_cap, out_len);
    }
}

/* ------------------------------------------------------------------------- */
/* Frontmost app, focused window, and desktop focus                          */
/* ------------------------------------------------------------------------- */

/* Recovers real PID for trampoline-launched bundles reporting `pid == -1`. */
static bool sm_resolve_application_pid(NSRunningApplication *application, int32_t *out_pid) {
    int32_t pid = (int32_t)application.processIdentifier;
    if (pid > 0) {
        *out_pid = pid;
        return true;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return false;
    }
    CFIndex count = CFArrayGetCount(list);
    int32_t *checked = count > 0 ? (int32_t *)malloc((size_t)count * sizeof(*checked)) : NULL;
    size_t checked_len = 0;
    bool found = false;

    for (CFIndex i = 0; i < count; i++) {
        const void *raw = CFArrayGetValueAtIndex(list, i);
        if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef dict = (CFDictionaryRef)raw;
        int64_t layer = 0;
        int64_t owner_pid = 0;
        if (!sm_dict_i64(dict, kCGWindowLayer, &layer)
            || !sm_dict_i64(dict, kCGWindowOwnerPID, &owner_pid)) {
            continue;
        }
        if ((layer != SM_LAYER_NORMAL && layer != SM_LAYER_FLOATING)
            || owner_pid <= 0 || owner_pid > (int64_t)INT32_MAX) {
            continue;
        }
        int32_t candidate_pid = (int32_t)owner_pid;
        if (checked != NULL) {
            if (sm_pid_list_contains(checked, checked_len, candidate_pid)) {
                continue;
            }
            checked[checked_len++] = candidate_pid;
        }
        NSRunningApplication *candidate =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)candidate_pid];
        if (candidate != nil && [candidate isEqual:application]) {
            *out_pid = candidate_pid;
            found = true;
            break;
        }
    }
    free(checked);
    CFRelease(list);
    return found;
}

int32_t spaceman_mac_frontmost_app(SmAppId *out_app) {
    if (out_app == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSRunningApplication *application = NSWorkspace.sharedWorkspace.frontmostApplication;
        if (application == nil) {
            return SM_ERR_NOT_FOUND;
        }
        NSString *bundle = application.bundleIdentifier;
        const char *utf8 = bundle != nil ? bundle.UTF8String : NULL;
        if (utf8 != NULL && strcmp(utf8, kLockScreenBundleId) == 0) {
            return SM_ERR_NOT_FOUND;
        }
        int32_t pid = 0;
        if (!sm_resolve_application_pid(application, &pid)) {
            return SM_ERR_NOT_FOUND;
        }
        out_app->launched_at = sm_launch_time_for_app(application, pid);
        out_app->pid = pid;
        out_app->reserved = 0;
        return SM_OK;
    }
}

int32_t spaceman_mac_focused_window(SmWindowId *out_window) {
    if (out_window == NULL) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        /* `spaceman_mac_frontmost_app` intentionally reports Spaceman's own PID for
         * `ctl debug` and activation-change tracking; skip AX self-queries here so
         * inspecting focus while Settings is key never blocks on our own AX server. */
        SmAppId app = { 0, 0, 0 };
        if (spaceman_mac_frontmost_app(&app) != SM_OK) {
            return SM_ERR_NOT_FOUND;
        }
        if (sm_is_own_pid(app.pid)) {
            uint32_t wid = sm_own_key_window_id();
            if (wid == 0) {
                return SM_ERR_NOT_FOUND;
            }
            out_window->launched_at = app.launched_at;
            out_window->pid = app.pid;
            out_window->window_id = wid;
            return SM_OK;
        }
        AXUIElementRef app_el = sm_ax_create_app(app.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
        if (app_el == NULL) {
            return SM_ERR_UNAVAILABLE;
        }
        AXError err = kAXErrorSuccess;
        CFTypeRef raw = sm_ax_copy_attr(app_el, CFSTR("AXFocusedWindow"), &err);
        CFRelease(app_el);
        if (raw == NULL || CFGetTypeID(raw) != AXUIElementGetTypeID()) {
            if (raw != NULL) {
                CFRelease(raw);
            }
            return SM_ERR_NOT_FOUND;
        }
        AXUIElementRef focused = (AXUIElementRef)raw;
        AXUIElementRef parent = sm_ax_copy_sheet_parent(focused);
        AXUIElementRef target = parent != NULL ? parent : focused;
        CGWindowID wid = 0;
        AXError wid_err = sm_ax_get_window(target, &wid);
        if (parent != NULL) {
            CFRelease(parent);
        }
        CFRelease(focused);
        if (wid_err != kAXErrorSuccess || wid == 0) {
            return SM_ERR_NOT_FOUND;
        }
        out_window->launched_at = app.launched_at;
        out_window->pid = app.pid;
        out_window->window_id = wid;
        return SM_OK;
    }
}

uint8_t spaceman_mac_frontmost_is_desktop(void) {
    @autoreleasepool {
        SmAppId app = { 0, 0, 0 };
        if (spaceman_mac_frontmost_app(&app) != SM_OK || sm_is_own_pid(app.pid)) {
            return 0u;
        }
        AXUIElementRef app_el = sm_ax_create_app(app.pid, SM_AX_TIMEOUT_DEFAULT_SEC);
        if (app_el == NULL) {
            return 0u;
        }
        AXError err = kAXErrorSuccess;
        CFTypeRef focused_raw = sm_ax_copy_attr(app_el, CFSTR("AXFocusedWindow"), &err);
        CFRelease(app_el);
        if (focused_raw == NULL || CFGetTypeID(focused_raw) != AXUIElementGetTypeID()) {
            if (focused_raw != NULL) {
                CFRelease(focused_raw);
            }
            return 0u;
        }
        AXUIElementRef focused = (AXUIElementRef)focused_raw;
        sm_ax_set_timeout(focused, SM_AX_TIMEOUT_DEFAULT_SEC);
        CFTypeRef role_raw = sm_ax_copy_attr(focused, CFSTR("AXRole"), &err);
        CFTypeRef sub_raw = sm_ax_copy_attr(focused, CFSTR("AXSubrole"), &err);
        CFRelease(focused);

        CFStringRef role = (role_raw != NULL && CFGetTypeID(role_raw) == CFStringGetTypeID())
            ? (CFStringRef)role_raw
            : NULL;
        CFStringRef subrole = (sub_raw != NULL && CFGetTypeID(sub_raw) == CFStringGetTypeID())
            ? (CFStringRef)sub_raw
            : NULL;
        bool is_desktop = sm_ax_is_desktop_role(role, subrole);
        if (sub_raw != NULL) {
            CFRelease(sub_raw);
        }
        if (role_raw != NULL) {
            CFRelease(role_raw);
        }
        return is_desktop ? 1u : 0u;
    }
}
