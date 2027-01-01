/* Off-screen modal rescue checks (`pkg/spaceman/macos/mac/observe/rescue.m`).
 *
 * Implements `sm_is_rescuable_window_element` (`internal.h`) and
 * `spaceman_mac_is_rescuable_offscreen`.
 */

#include "observe/observe_shared.h"
#include "spaceman_mac_test.h"

/* ------------------------------------------------------------------------- */
/* Off-screen modal rescue check (`internal.h` + C ABI)                      */
/* ------------------------------------------------------------------------- */

/* Whether the app's own `AXFocusedWindow` (already verified to be a non-minimized,
 * non-fullscreen, movable `AXWindow` of at least `SM_MIN_MANAGEABLE_DIM` on both axes) has a
 * layer and `AXSubrole` eligible for off-screen modal rescue (#963). Allows missing, empty, and
 * `AXUnknown` subroles plus known `SmWindowSubrole`s while rejecting tooltips, help tags,
 * popovers, and desktop surfaces. */
static bool sm_is_rescuable_focused_offscreen_window(int64_t layer, const char *subrole) {
    if (!sm_is_modal_rescue_layer(layer)) {
        return false;
    }
    if (subrole == NULL || subrole[0] == '\0' || strcmp(subrole, "AXUnknown") == 0) {
        return true;
    }
    SmWindowSubrole parsed = SM_SUBROLE_STANDARD;
    return sm_obs_parse_subrole_bytes((const uint8_t *)subrole, strlen(subrole), &parsed);
}

static void sm_log_modal_reject(
    SmWindowId id,
    const char *bundle_id,
    int64_t layer,
    bool is_focused,
    const char *reason
) {
    if (!is_focused) {
        return;
    }
    SmAppId app = { .launched_at = id.launched_at, .pid = id.pid, .reserved = 0 };
    char detail[SM_MAX_AX_TOKEN_CHARS * 4u + 96u];
    snprintf(detail, sizeof(detail), "wid=%u layer=%lld %s",
             (unsigned)id.window_id, (long long)layer, reason);
    sm_obs_log_once(app, bundle_id, "modal-reject", detail);
}

static void sm_log_modal_reject_status(
    SmWindowId id,
    const char *bundle_id,
    int64_t layer,
    bool is_focused,
    const char *label,
    AXError err
) {
    if (!is_focused) {
        return;
    }
    char code_buf[32];
    char reason[96];
    snprintf(reason, sizeof(reason), "%s=%s",
             label, sm_ax_status_name(err, code_buf, sizeof(code_buf)));
    sm_log_modal_reject(id, bundle_id, layer, true, reason);
}

bool sm_is_rescuable_window_element(
    SmWindowId id,
    const char *bundle_id,
    bool accessory,
    int64_t layer,
    bool is_focused,
    AXUIElementRef window,
    AXError *out_err
) {
    if (out_err != NULL) {
        *out_err = kAXErrorSuccess;
    }
    if (window == NULL) {
        return false;
    }
    const char *bid = bundle_id != NULL ? bundle_id : "unknown";
    size_t bid_len = strlen(bid);

    SmWindowAttrs attrs;
    sm_obs_attrs_read(&attrs, window);
    SmSensitiveStr doc;
    sm_obs_sstr_init(&doc);
    bool result = false;
    AXError transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;

    CFTypeRef role_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_ROLE, CFStringGetTypeID(), &err);
    if (role_raw == NULL) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "AXRole", err);
        if (sm_is_transient_ax_error(err)) {
            transient = err;
        }
        goto done;
    }
    bool is_window = CFStringCompare((CFStringRef)role_raw, CFSTR("AXWindow"), 0)
        == kCFCompareEqualTo;
    if (!is_window && is_focused) {
        SmSensitiveStr role_s;
        sm_obs_sstr_init(&role_s);
        (void)sm_obs_cfstr_to_sstr((CFStringRef)role_raw, &role_s);
        char safe[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
        sm_obs_sanitize_ax_token(role_s.data != NULL ? role_s.data : "", safe, sizeof(safe));
        sm_obs_sstr_free(&role_s);
        char reason[SM_MAX_AX_TOKEN_CHARS * 4u + 32u];
        snprintf(reason, sizeof(reason), "AXRole=%s", safe);
        sm_log_modal_reject(id, bid, layer, true, reason);
    }
    CFRelease(role_raw);
    if (!is_window) {
        goto done;
    }

    SmSensitiveStr sub_str;
    sm_obs_sstr_init(&sub_str);
    bool has_subrole = false;
    CFTypeRef sub_raw = sm_obs_attrs_copy_typed(&attrs, SM_ATTR_SUBROLE, CFStringGetTypeID(), &err);
    if (sub_raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            sm_log_modal_reject_status(id, bid, layer, is_focused, "AXSubrole", err);
            transient = err;
            goto done;
        }
    } else {
        has_subrole = sm_obs_cfstr_to_sstr((CFStringRef)sub_raw, &sub_str);
        CFRelease(sub_raw);
    }
    const char *raw_subrole = has_subrole ? (sub_str.data != NULL ? sub_str.data : "") : NULL;
    SmWindowSubrole subrole = SM_SUBROLE_STANDARD;
    bool parsed = has_subrole
        && sm_obs_parse_subrole_bytes((const uint8_t *)sub_str.data, sub_str.len, &subrole);
    if (is_focused) {
        if (!sm_is_rescuable_focused_offscreen_window(layer, raw_subrole)) {
            char safe[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
            if (raw_subrole != NULL) {
                sm_obs_sanitize_ax_token(raw_subrole, safe, sizeof(safe));
            } else {
                snprintf(safe, sizeof(safe), "none");
            }
            char reason[SM_MAX_AX_TOKEN_CHARS * 4u + 32u];
            snprintf(reason, sizeof(reason), "AXSubrole=%s", safe);
            sm_log_modal_reject(id, bid, layer, true, reason);
            sm_obs_sstr_free(&sub_str);
            goto done;
        }
    } else if (!parsed) {
        sm_obs_sstr_free(&sub_str);
        goto done;
    }
    sm_obs_sstr_free(&sub_str);

    bool minimized = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_MINIMIZED, &minimized, &err)
        && sm_is_transient_ax_error(err)) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "AXMinimized", err);
        transient = err;
        goto done;
    }
    bool fullscreen_native = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_FULLSCREEN, &fullscreen_native, &err)
        && sm_is_transient_ax_error(err)) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "AXFullScreen", err);
        transient = err;
        goto done;
    }
    if (minimized || fullscreen_native) {
        if (is_focused) {
            char reason[64];
            snprintf(reason, sizeof(reason), "minimized=%s fullscreen=%s",
                     minimized ? "true" : "false",
                     fullscreen_native ? "true" : "false");
            sm_log_modal_reject(id, bid, layer, true, reason);
        }
        goto done;
    }

    bool has_frame = false;
    SmRect frame = { 0, 0, 0, 0 };
    if (!sm_obs_attrs_frame_result(&attrs, &has_frame, &frame, &err)) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "frame", err);
        if (sm_is_transient_ax_error(err)) {
            transient = err;
        }
        goto done;
    }
    if (!has_frame) {
        sm_log_modal_reject(id, bid, layer, is_focused, "frame=none");
        goto done;
    }
    if (frame.width < SM_MIN_MANAGEABLE_DIM || frame.height < SM_MIN_MANAGEABLE_DIM) {
        sm_log_modal_reject(id, bid, layer, is_focused, "tiny frame");
        goto done;
    }

    bool pos_settable = sm_obs_attrs_is_settable(&attrs, CFSTR("AXPosition"), &err);
    if (err != kAXErrorSuccess) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "AXPosition", err);
        if (sm_is_transient_ax_error(err)) {
            transient = err;
        }
        goto done;
    }
    if (!pos_settable) {
        sm_log_modal_reject(id, bid, layer, is_focused, "AXPosition not settable");
        goto done;
    }
    if (is_focused) {
        result = true;
        goto done;
    }

    CFTypeRef doc_raw = NULL;
    if (!sm_obs_attrs_optional_typed(&attrs, SM_ATTR_DOCUMENT, CFStringGetTypeID(), &doc_raw, &transient)) {
        goto done;
    }
    if (doc_raw != NULL) {
        (void)sm_obs_cfstr_to_sstr((CFStringRef)doc_raw, &doc);
        CFRelease(doc_raw);
        sm_obs_normalize_document_inplace(&doc);
    }

    bool modal = false;
    if (!sm_obs_attrs_optional_bool(&attrs, SM_ATTR_MODAL, &modal, &err)
        && sm_is_transient_ax_error(err)) {
        transient = err;
        goto done;
    }

    SmDialogHint hint = { false, false, false, false };
    CFTypeRef ident_raw = NULL;
    if (!sm_obs_attrs_optional_typed(
            &attrs, SM_ATTR_IDENTIFIER, CFStringGetTypeID(), &ident_raw, &transient)) {
        goto done;
    }
    if (ident_raw != NULL) {
        SmSensitiveStr ident;
        sm_obs_sstr_init(&ident);
        if (sm_obs_cfstr_to_sstr((CFStringRef)ident_raw, &ident)) {
            hint.file_panel = sm_obs_is_file_panel_identifier((const uint8_t *)ident.data, ident.len);
        }
        sm_obs_sstr_free(&ident);
        CFRelease(ident_raw);
    }

    CFTypeRef cancel_raw = NULL;
    if (!sm_obs_attrs_optional_typed(
            &attrs, SM_ATTR_CANCEL_BUTTON, AXUIElementGetTypeID(), &cancel_raw, &transient)) {
        goto done;
    }
    if (cancel_raw != NULL) {
        hint.cancel_button = true;
        CFRelease(cancel_raw);
    }

    CFTypeRef default_raw = NULL;
    if (!sm_obs_attrs_optional_typed(
            &attrs, SM_ATTR_DEFAULT_BUTTON, AXUIElementGetTypeID(), &default_raw, &transient)) {
        goto done;
    }
    if (default_raw != NULL) {
        hint.default_button = true;
        CFRelease(default_raw);
    }

    CFTypeRef title_ui_raw = NULL;
    if (!sm_obs_attrs_optional_typed(
            &attrs, SM_ATTR_TITLE_UI_ELEMENT, AXUIElementGetTypeID(), &title_ui_raw, &transient)) {
        goto done;
    }
    bool has_title_ui = title_ui_raw != NULL;
    if (title_ui_raw != NULL) {
        CFRelease(title_ui_raw);
    }
    hint.browser_popup = sm_obs_is_chromium_popup(
        (const uint8_t *)bid, bid_len, has_title_ui,
        doc.present, (const uint8_t *)doc.data, doc.len);

    SmTitleButton close_enabled = SM_BTN_ABSENT;
    if (!sm_obs_title_button_result(&attrs, SM_ATTR_CLOSE_BUTTON, &close_enabled, &transient)) {
        goto done;
    }
    SmTitleButton close_btn = close_enabled;
    if (subrole == SM_SUBROLE_STANDARD) {
        if (!sm_obs_present_button_result(&attrs, SM_ATTR_CLOSE_BUTTON, &close_btn, &transient)) {
            goto done;
        }
    }
    SmTitleButton fullscreen_btn = SM_BTN_ABSENT;
    if (accessory) {
        if (!sm_obs_title_button_result(
                &attrs, SM_ATTR_FULLSCREEN_BUTTON, &fullscreen_btn, &transient)) {
            goto done;
        }
    } else {
        if (!sm_obs_present_button_result(
                &attrs, SM_ATTR_FULLSCREEN_BUTTON, &fullscreen_btn, &transient)) {
            goto done;
        }
    }
    SmTitleButton zoom_btn = SM_BTN_ABSENT;
    SmTitleButton minimize_btn = SM_BTN_ABSENT;
    if (layer == SM_LAYER_FLOATING && !accessory && subrole == SM_SUBROLE_STANDARD) {
        if (!sm_obs_title_button_result(&attrs, SM_ATTR_ZOOM_BUTTON, &zoom_btn, &transient)) {
            goto done;
        }
        if (!sm_obs_element_button_result(
                window, CFSTR("AXMinimizeButton"), &minimize_btn, &transient)) {
            goto done;
        }
    }

    SmOffscreenDialogTraits traits = {
        .layer = layer,
        .accessory = accessory,
        .subrole = subrole,
        .modal = modal,
        .bar = { .fullscreen = fullscreen_btn, .zoom = zoom_btn, .close = close_btn },
        .close_enabled = close_enabled,
        .minimize_enabled = minimize_btn,
        .hint = hint,
    };
    result = sm_obs_is_rescuable_offscreen_dialog(traits);

done:
    sm_obs_sstr_free(&doc);
    sm_obs_attrs_free(&attrs);
    if (out_err != NULL) {
        *out_err = transient;
    }
    return result;
}

int32_t spaceman_mac_is_rescuable_offscreen(const SmWindowId *window, uint8_t *out_rescuable) {
    if (window == NULL || out_rescuable == NULL) {
        return SM_ERR_INVALID;
    }
    *out_rescuable = 0u;
    @autoreleasepool {
        SmRect tmp_rect;
        int64_t layer = 0;
        if (spaceman_mac_modal_window_frame(window, &tmp_rect, &layer) != SM_OK) {
            return SM_OK;
        }
        SmAppId app_id = { .launched_at = window->launched_at, .pid = window->pid, .reserved = 0 };
        NSRunningApplication *running = sm_running_app_for_id(app_id);
        if (running == nil || running.isHidden) {
            return SM_OK;
        }
        bool accessory = running.activationPolicy == NSApplicationActivationPolicyAccessory;
        NSString *bundle_ns = running.bundleIdentifier;
        const char *bundle_id = (bundle_ns != nil && bundle_ns.UTF8String != NULL)
            ? bundle_ns.UTF8String
            : "unknown";

        AXUIElementRef app_el = sm_ax_create_app(window->pid, SM_AX_TIMEOUT_DEFAULT_SEC);
        if (app_el == NULL) {
            return SM_ERR_UNAVAILABLE;
        }

        uint64_t focused_started = spaceman_mac_now_ns();
        bool focused_transient = false;
        AXError err = kAXErrorSuccess;
        CFTypeRef focused_raw = sm_ax_copy_attr(app_el, CFSTR("AXFocusedWindow"), &err);
        if (focused_raw != NULL) {
            if (CFGetTypeID(focused_raw) == AXUIElementGetTypeID()) {
                AXUIElementRef focused = (AXUIElementRef)focused_raw;
                sm_ax_set_timeout(focused, SM_AX_TIMEOUT_DEFAULT_SEC);
                CGWindowID wid = 0;
                if (sm_ax_get_window(focused, &wid) == kAXErrorSuccess
                    && wid == window->window_id) {
                    AXError r_err = kAXErrorSuccess;
                    bool ok = sm_is_rescuable_window_element(
                        *window, bundle_id, accessory, layer, true, focused, &r_err);
                    CFRelease(focused_raw);
                    CFRelease(app_el);
                    if (r_err != kAXErrorSuccess) {
                        return SM_ERR_UNAVAILABLE;
                    }
                    *out_rescuable = ok ? 1u : 0u;
                    return SM_OK;
                }
            }
            CFRelease(focused_raw);
        } else if (err == kAXErrorAPIDisabled || sm_unanswered(err, focused_started)) {
            CFRelease(app_el);
            return SM_ERR_UNAVAILABLE;
        } else if (sm_is_transient_ax_error(err)) {
            focused_transient = true;
        }

        CFTypeRef windows_raw = sm_ax_copy_attr(app_el, CFSTR("AXWindows"), &err);
        CFRelease(app_el);
        if (windows_raw == NULL || CFGetTypeID(windows_raw) != CFArrayGetTypeID()) {
            if (windows_raw != NULL) {
                CFRelease(windows_raw);
                err = kAXErrorIllegalArgument;
            }
            if (sm_is_transient_ax_error(err) || focused_transient) {
                return SM_ERR_UNAVAILABLE;
            }
            return SM_OK;
        }

        CFArrayRef windows = (CFArrayRef)windows_raw;
        CFIndex count = CFArrayGetCount(windows);
        for (CFIndex i = 0; i < count; i++) {
            const void *raw = CFArrayGetValueAtIndex(windows, i);
            if (raw == NULL || CFGetTypeID((CFTypeRef)raw) != AXUIElementGetTypeID()) {
                continue;
            }
            AXUIElementRef el = (AXUIElementRef)raw;
            sm_ax_set_timeout(el, SM_AX_TIMEOUT_DEFAULT_SEC);
            CGWindowID wid = 0;
            if (sm_ax_get_window(el, &wid) == kAXErrorSuccess && wid == window->window_id) {
                AXError r_err = kAXErrorSuccess;
                bool ok = sm_is_rescuable_window_element(
                    *window, bundle_id, accessory, layer, false, el, &r_err);
                CFRelease(windows);
                if (r_err != kAXErrorSuccess) {
                    return SM_ERR_UNAVAILABLE;
                }
                *out_rescuable = ok ? 1u : 0u;
                return SM_OK;
            }
        }
        CFRelease(windows);
        return focused_transient ? SM_ERR_UNAVAILABLE : SM_OK;
    }
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hook (`observe/rescue.m`)                                */
/* ------------------------------------------------------------------------- */

SM_TEST_HOOK int32_t spaceman_mac_test_focused_offscreen_rescuable(void) {
    static const int64_t kAllowedLayers[3] = { 0, 3, 8 };
    static const char *const kAllowedSubroles[8] = {
        NULL,
        "",
        "AXUnknown",
        "AXStandardWindow",
        "AXDialog",
        "AXSystemDialog",
        "AXFloatingWindow",
        "AXSystemFloatingWindow",
    };
    static const char *const kRejectedSubroles[4] = {
        "AXTooltip",
        "AXHelpTag",
        "AXPopover",
        "AXDesktop",
    };
    static const int64_t kRejectedLayers[6] = { -1, 1, 4, 20, 25, 101 };

    int32_t check = 1;
    for (size_t li = 0; li < 3u; li++) {
        for (size_t si = 0; si < 8u; si++) {
            if (!sm_is_rescuable_focused_offscreen_window(kAllowedLayers[li], kAllowedSubroles[si])) {
                return check;
            }
            check++;
        }
        for (size_t ri = 0; ri < 4u; ri++) {
            if (sm_is_rescuable_focused_offscreen_window(kAllowedLayers[li], kRejectedSubroles[ri])) {
                return check;
            }
            check++;
        }
    }
    for (size_t li = 0; li < 6u; li++) {
        if (sm_is_rescuable_focused_offscreen_window(kRejectedLayers[li], "AXDialog")) {
            return check;
        }
        check++;
    }
    return 0;
}
