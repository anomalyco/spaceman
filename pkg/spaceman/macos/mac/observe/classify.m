/* Pure window classification (`pkg/spaceman/macos/mac/observe/classify.m`).
 *
 * Faithful port of oracle `src/macos/classify.rs`.
 */

#include "observe/observe_shared.h"
#include "spaceman_mac_test.h"

/* ------------------------------------------------------------------------- */
/* Pure window classification (`classify.rs`)                                */
/* ------------------------------------------------------------------------- */

static const char *const kChromiumHiddenTitleBundles[] = {
    "com.google.Chrome",
    "org.chromium.Chromium",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "net.imput.helium",
    "company.thebrowser.Browser",
    "company.thebrowser.dia",
    "com.operasoftware.Opera",
    "com.operasoftware.OperaGX",
    "com.operasoftware.OperaNext",
    "com.operasoftware.OperaDeveloper",
};

static uint8_t sm_ascii_lower(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c - 'A' + 'a') : c;
}

static bool sm_bytes_eq_ascii_ci(const uint8_t *a, size_t a_len, const char *b) {
    size_t b_len = strlen(b);
    if (a_len != b_len) {
        return false;
    }
    for (size_t i = 0; i < a_len; i++) {
        if (sm_ascii_lower(a[i]) != sm_ascii_lower((uint8_t)b[i])) {
            return false;
        }
    }
    return true;
}

static bool sm_bytes_starts_with_ascii_ci(const uint8_t *a, size_t a_len, const char *prefix) {
    size_t p_len = strlen(prefix);
    if (a_len < p_len) {
        return false;
    }
    for (size_t i = 0; i < p_len; i++) {
        if (sm_ascii_lower(a[i]) != sm_ascii_lower((uint8_t)prefix[i])) {
            return false;
        }
    }
    return true;
}

static bool sm_bytes_eq(const uint8_t *a, size_t a_len, const char *b) {
    size_t b_len = strlen(b);
    return a_len == b_len && (a_len == 0 || memcmp(a, b, a_len) == 0);
}

__attribute__((visibility("hidden")))
bool sm_obs_parse_subrole_bytes(const uint8_t *s, size_t len, SmWindowSubrole *out) {
    if (sm_bytes_eq(s, len, "AXStandardWindow")) {
        *out = SM_SUBROLE_STANDARD;
        return true;
    }
    if (sm_bytes_eq(s, len, "AXDialog") || sm_bytes_eq(s, len, "AXSystemDialog")) {
        *out = SM_SUBROLE_DIALOG;
        return true;
    }
    if (sm_bytes_eq(s, len, "AXFloatingWindow")
        || sm_bytes_eq(s, len, "AXSystemFloatingWindow")) {
        *out = SM_SUBROLE_FLOATING;
        return true;
    }
    return false;
}

__attribute__((visibility("hidden")))
const char *sm_obs_subrole_name(SmWindowSubrole subrole) {
    switch (subrole) {
        case SM_SUBROLE_STANDARD: return "Standard";
        case SM_SUBROLE_DIALOG: return "Dialog";
        case SM_SUBROLE_FLOATING: return "Floating";
    }
    return "Unknown";
}

__attribute__((visibility("hidden")))
const char *sm_obs_button_name(SmTitleButton btn) {
    switch (btn) {
        case SM_BTN_ABSENT: return "Absent";
        case SM_BTN_DISABLED: return "Disabled";
        case SM_BTN_ENABLED: return "Enabled";
    }
    return "Absent";
}

static bool sm_title_bar_is_primary(SmTitleBar bar) {
    return bar.fullscreen != SM_BTN_ABSENT || bar.zoom == SM_BTN_ENABLED;
}

static bool sm_title_bar_is_buttonless(SmTitleBar bar) {
    return bar.close == SM_BTN_ABSENT
        && bar.fullscreen == SM_BTN_ABSENT
        && bar.zoom == SM_BTN_ABSENT;
}

static bool sm_matches_bundle_or_child(const uint8_t *bundle, size_t bundle_len, const char *base) {
    size_t base_len = strlen(base);
    if (bundle_len < base_len) {
        return false;
    }
    if (!sm_bytes_starts_with_ascii_ci(bundle, bundle_len, base)) {
        return false;
    }
    return bundle_len == base_len || bundle[base_len] == (uint8_t)'.';
}

static bool sm_is_devtools_document(const uint8_t *doc, size_t doc_len) {
    sm_obs_utf8_trim_start(&doc, &doc_len);
    return sm_bytes_starts_with_ascii_ci(doc, doc_len, "devtools://")
        || sm_bytes_starts_with_ascii_ci(doc, doc_len, "chrome-devtools://");
}

static bool sm_is_extension_document(const uint8_t *doc, size_t doc_len) {
    sm_obs_utf8_trim_start(&doc, &doc_len);
    return sm_bytes_starts_with_ascii_ci(doc, doc_len, "chrome-extension://")
        || sm_bytes_starts_with_ascii_ci(doc, doc_len, "extension://");
}

__attribute__((visibility("hidden")))
bool sm_obs_is_file_panel_identifier(const uint8_t *ident, size_t len) {
    return sm_bytes_eq_ascii_ci(ident, len, "open-panel")
        || sm_bytes_eq_ascii_ci(ident, len, "save-panel")
        || sm_bytes_eq_ascii_ci(ident, len, "nsopenpanel")
        || sm_bytes_eq_ascii_ci(ident, len, "nssavepanel");
}

__attribute__((visibility("hidden")))
bool sm_obs_is_chromium_popup(
    const uint8_t *bundle,
    size_t bundle_len,
    bool title_ui_element,
    bool has_doc,
    const uint8_t *doc,
    size_t doc_len
) {
    if (!title_ui_element || (has_doc && sm_is_devtools_document(doc, doc_len))) {
        return false;
    }
    size_t count = sizeof(kChromiumHiddenTitleBundles) / sizeof(kChromiumHiddenTitleBundles[0]);
    for (size_t i = 0; i < count; i++) {
        if (sm_matches_bundle_or_child(bundle, bundle_len, kChromiumHiddenTitleBundles[i])) {
            return true;
        }
    }
    return sm_matches_bundle_or_child(bundle, bundle_len, "com.vivaldi.Vivaldi")
        && has_doc
        && sm_is_extension_document(doc, doc_len);
}

__attribute__((visibility("hidden")))
bool sm_obs_needs_zoom_button(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
) {
    return subrole == SM_SUBROLE_STANDARD
        && !accessory
        && !modal
        && !hint.file_panel
        && !hint.cancel_button
        && !hint.browser_popup
        && bar.fullscreen == SM_BTN_ABSENT
        && (bar.close != SM_BTN_ABSENT || hint.default_button);
}

__attribute__((visibility("hidden")))
bool sm_obs_is_ignored(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
) {
    if (accessory && bar.fullscreen != SM_BTN_ENABLED && bar.close != SM_BTN_ENABLED) {
        return true;
    }
    if (subrole == SM_SUBROLE_STANDARD) {
        return false;
    }
    return bar.close != SM_BTN_ENABLED
        && bar.fullscreen == SM_BTN_ABSENT
        && !modal
        && !hint.file_panel
        && !hint.cancel_button
        && !hint.default_button;
}

__attribute__((visibility("hidden")))
bool sm_obs_is_dialog(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
) {
    if (subrole != SM_SUBROLE_STANDARD
        || modal
        || hint.file_panel
        || hint.cancel_button
        || hint.browser_popup
        || (sm_title_bar_is_buttonless(bar) && hint.default_button)) {
        return true;
    }
    if (accessory) {
        return bar.fullscreen != SM_BTN_ENABLED;
    }
    return bar.close != SM_BTN_ABSENT && !sm_title_bar_is_primary(bar);
}

__attribute__((visibility("hidden")))
bool sm_obs_is_rescuable_offscreen_dialog(SmOffscreenDialogTraits traits) {
    if (sm_obs_is_ignored(traits.accessory, traits.subrole, traits.modal, traits.bar, traits.hint)) {
        return false;
    }
    if (traits.layer == SM_LAYER_NORMAL || traits.layer == SM_LAYER_MODAL) {
        return true;
    }
    if (traits.layer == SM_LAYER_FLOATING) {
        if (traits.modal
            || traits.subrole == SM_SUBROLE_DIALOG
            || traits.hint.cancel_button
            || traits.hint.default_button
            || traits.hint.file_panel) {
            return true;
        }
        return !traits.accessory
            && !traits.hint.browser_popup
            && traits.subrole == SM_SUBROLE_STANDARD
            && traits.close_enabled == SM_BTN_ENABLED
            && (!sm_title_bar_is_primary(traits.bar)
                || traits.minimize_enabled != SM_BTN_ENABLED);
    }
    return false;
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hook (`spaceman_mac_test_classify`)                      */
/* ------------------------------------------------------------------------- */

/* Little-endian payload (no SMW1 header):
 *   i64 layer
 *   u8  accessory        (0/1)
 *   str subrole          (e.g. "AXStandardWindow")
 *   u8  modal            (0/1)
 *   u8  fullscreen       (0=Absent, 1=Disabled, 2=Enabled)
 *   u8  zoom             (0=Absent, 1=Disabled, 2=Enabled)
 *   u8  close            (0=Absent, 1=Disabled, 2=Enabled)
 *   u8  close_enabled    (0=Absent, 1=Disabled, 2=Enabled)
 *   u8  minimize_enabled (0=Absent, 1=Disabled, 2=Enabled)
 *   u8  cancel_button    (0/1)
 *   u8  default_button   (0/1)
 *   u8  title_ui_element (0/1)
 *   str bundle_id
 *   opt_str identifier
 *   opt_str document
 *
 * Returns `UINT32_MAX` on malformed input, otherwise a bitmask:
 *   bit 0: valid_subrole
 *   bit 1: is_ignored
 *   bit 2: is_dialog
 *   bit 3: needs_zoom_button
 *   bit 4: is_rescuable_offscreen_dialog
 *   bit 5: is_chromium_popup
 *   bit 6: is_file_panel_identifier
 *   bit 7: is_primary
 *   bit 8: is_buttonless
 */
SM_TEST_HOOK uint32_t spaceman_mac_test_classify(const uint8_t *payload, uint64_t payload_len) {
    if (payload_len > 0 && payload == NULL) {
        return UINT32_MAX;
    }
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    int64_t layer = 0;
    uint8_t accessory_u8 = 0;
    const uint8_t *sub_ptr = NULL;
    uint32_t sub_len = 0;
    uint8_t modal_u8 = 0;
    uint8_t fs_u8 = 0;
    uint8_t zoom_u8 = 0;
    uint8_t close_u8 = 0;
    uint8_t close_en_u8 = 0;
    uint8_t min_en_u8 = 0;
    uint8_t cancel_u8 = 0;
    uint8_t default_u8 = 0;
    uint8_t title_ui_u8 = 0;
    const uint8_t *bid_ptr = NULL;
    uint32_t bid_len = 0;
    bool has_ident = false;
    const uint8_t *ident_ptr = NULL;
    uint32_t ident_len = 0;
    bool has_doc = false;
    const uint8_t *doc_ptr = NULL;
    uint32_t doc_len = 0;

    if (!sm_read_i64(&r, &layer)
        || !sm_read_u8(&r, &accessory_u8)
        || !sm_read_str(&r, &sub_ptr, &sub_len)
        || !sm_read_u8(&r, &modal_u8)
        || !sm_read_u8(&r, &fs_u8)
        || !sm_read_u8(&r, &zoom_u8)
        || !sm_read_u8(&r, &close_u8)
        || !sm_read_u8(&r, &close_en_u8)
        || !sm_read_u8(&r, &min_en_u8)
        || !sm_read_u8(&r, &cancel_u8)
        || !sm_read_u8(&r, &default_u8)
        || !sm_read_u8(&r, &title_ui_u8)
        || !sm_read_str(&r, &bid_ptr, &bid_len)
        || !sm_read_opt_str(&r, &has_ident, &ident_ptr, &ident_len)
        || !sm_read_opt_str(&r, &has_doc, &doc_ptr, &doc_len)
        || sm_reader_remaining(&r) != 0) {
        return UINT32_MAX;
    }
    if (accessory_u8 > 1 || modal_u8 > 1 || cancel_u8 > 1 || default_u8 > 1 || title_ui_u8 > 1
        || fs_u8 > 2 || zoom_u8 > 2 || close_u8 > 2 || close_en_u8 > 2 || min_en_u8 > 2) {
        return UINT32_MAX;
    }

    SmTitleBar bar = {
        .fullscreen = (SmTitleButton)fs_u8,
        .zoom = (SmTitleButton)zoom_u8,
        .close = (SmTitleButton)close_u8,
    };
    bool file_panel = has_ident && sm_obs_is_file_panel_identifier(ident_ptr, (size_t)ident_len);
    bool popup = sm_obs_is_chromium_popup(
        bid_ptr, (size_t)bid_len, title_ui_u8 != 0, has_doc, doc_ptr, (size_t)doc_len);
    SmDialogHint hint = {
        .file_panel = file_panel,
        .cancel_button = cancel_u8 != 0,
        .default_button = default_u8 != 0,
        .browser_popup = popup,
    };

    uint32_t bits = 0;
    if (popup) {
        bits |= (1u << 5);
    }
    if (file_panel) {
        bits |= (1u << 6);
    }
    if (sm_title_bar_is_primary(bar)) {
        bits |= (1u << 7);
    }
    if (sm_title_bar_is_buttonless(bar)) {
        bits |= (1u << 8);
    }

    SmWindowSubrole subrole = SM_SUBROLE_STANDARD;
    if (!sm_obs_parse_subrole_bytes(sub_ptr, (size_t)sub_len, &subrole)) {
        return bits;
    }
    bits |= (1u << 0);
    bool accessory = accessory_u8 != 0;
    bool modal = modal_u8 != 0;
    if (sm_obs_is_ignored(accessory, subrole, modal, bar, hint)) {
        bits |= (1u << 1);
    }
    if (sm_obs_is_dialog(accessory, subrole, modal, bar, hint)) {
        bits |= (1u << 2);
    }
    if (sm_obs_needs_zoom_button(accessory, subrole, modal, bar, hint)) {
        bits |= (1u << 3);
    }
    SmOffscreenDialogTraits traits = {
        .layer = layer,
        .accessory = accessory,
        .subrole = subrole,
        .modal = modal,
        .bar = bar,
        .close_enabled = (SmTitleButton)close_en_u8,
        .minimize_enabled = (SmTitleButton)min_en_u8,
        .hint = hint,
    };
    if (sm_obs_is_rescuable_offscreen_dialog(traits)) {
        bits |= (1u << 4);
    }
    return bits;
}
