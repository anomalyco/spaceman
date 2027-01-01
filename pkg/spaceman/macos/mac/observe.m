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

#include "internal.h"
#include "spaceman_mac_test.h"

#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Matches oracle `layout_tree::MIN_TILE_EXTENT` (#702). */
#define SM_MIN_MANAGEABLE_DIM 50
/* Matches oracle `window_memory::MAX_DOCUMENT_LEN`. */
#define SM_MAX_DOCUMENT_CHARS 1024u
/* Matches oracle `observe.rs` diagnostic deduplication limits. */
#define SM_MAX_LOGGED_DIAGNOSTICS 256u
#define SM_MAX_AX_TOKEN_CHARS     64u

static const char *const kLockScreenBundleId = "com.apple.loginwindow";

/* ------------------------------------------------------------------------- */
/* Small numeric, geometry, UTF-8, and sensitive-string helpers              */
/* ------------------------------------------------------------------------- */

static void sm_obs_patch_u8(SmBuf *b, size_t offset, uint8_t value) {
    if (!b->oom && offset < b->len) {
        b->data[offset] = value;
    }
}

typedef struct SmSensitiveStr {
    char *data;
    size_t len;
    size_t cap;
    bool present;
} SmSensitiveStr;

static void sm_sstr_init(SmSensitiveStr *s) {
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
    s->present = false;
}

static void sm_sstr_free(SmSensitiveStr *s) {
    if (s->data != NULL && s->cap > 0) {
        sm_mem_wipe(s->data, s->cap);
    }
    free(s->data);
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
    s->present = false;
}

static bool sm_cfstr_to_sstr(CFStringRef str, SmSensitiveStr *out) {
    sm_sstr_free(out);
    if (str == NULL) {
        return false;
    }
    CFIndex utf16_len = CFStringGetLength(str);
    if (utf16_len < 0) {
        return false;
    }
    if (utf16_len == 0) {
        out->present = true;
        return true;
    }
    CFRange range = CFRangeMake(0, utf16_len);
    CFIndex needed = 0;
    CFIndex converted = CFStringGetBytes(
        str, range, kCFStringEncodingUTF8, 0, false, NULL, 0, &needed);
    if (converted == utf16_len && needed >= 0) {
        size_t cap = (size_t)needed + 1u;
        char *buf = (char *)malloc(cap);
        if (buf == NULL) {
            return false;
        }
        CFIndex used = 0;
        CFIndex written_units = CFStringGetBytes(
            str, range, kCFStringEncodingUTF8, 0, false, (UInt8 *)buf, needed, &used);
        if (written_units != utf16_len || used < 0 || used > needed) {
            sm_mem_wipe(buf, cap);
            free(buf);
            return false;
        }
        buf[used] = '\0';
        out->data = buf;
        out->len = (size_t)used;
        out->cap = cap;
        out->present = true;
        return true;
    }

    /* Lossy UTF-16 fallback: emit U+FFFD for unpaired surrogates instead of ASCII '?'. */
    size_t unit_count = (size_t)utf16_len;
    if (unit_count > (SIZE_MAX - 1u) / 3u || unit_count > SIZE_MAX / sizeof(UniChar)) {
        return false;
    }
    size_t units_bytes = unit_count * sizeof(UniChar);
    UniChar *units = (UniChar *)malloc(units_bytes);
    if (units == NULL) {
        return false;
    }
    CFStringGetCharacters(str, range, units);

    size_t cap = unit_count * 3u + 1u;
    char *buf = (char *)malloc(cap);
    if (buf == NULL) {
        sm_mem_wipe(units, units_bytes);
        free(units);
        return false;
    }
    size_t pos = 0;
    for (size_t i = 0; i < unit_count; i++) {
        uint32_t u = (uint32_t)units[i];
        uint32_t cp = 0xFFFDu;
        if (u >= 0xD800u && u <= 0xDBFFu) {
            if (i + 1u < unit_count) {
                uint32_t low = (uint32_t)units[i + 1u];
                if (low >= 0xDC00u && low <= 0xDFFFu) {
                    cp = 0x10000u + (((u - 0xD800u) << 10) | (low - 0xDC00u));
                    i++;
                }
            }
        } else if (u < 0xDC00u || u > 0xDFFFu) {
            cp = u;
        }
        if (cp < 0x80u) {
            buf[pos++] = (char)cp;
        } else if (cp < 0x800u) {
            buf[pos++] = (char)(0xC0u | (cp >> 6));
            buf[pos++] = (char)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            buf[pos++] = (char)(0xE0u | (cp >> 12));
            buf[pos++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            buf[pos++] = (char)(0x80u | (cp & 0x3Fu));
        } else {
            buf[pos++] = (char)(0xF0u | (cp >> 18));
            buf[pos++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
            buf[pos++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            buf[pos++] = (char)(0x80u | (cp & 0x3Fu));
        }
    }
    sm_mem_wipe(units, units_bytes);
    free(units);
    buf[pos] = '\0';
    out->data = buf;
    out->len = pos;
    out->cap = cap;
    out->present = true;
    return true;
}

/* Exact Unicode `White_Space` property matching Rust's `char::is_whitespace`. */
static bool sm_is_unicode_whitespace(uint32_t cp) {
    return (cp >= 0x0009u && cp <= 0x000Du)
        || cp == 0x0020u
        || cp == 0x0085u
        || cp == 0x00A0u
        || cp == 0x1680u
        || (cp >= 0x2000u && cp <= 0x200Au)
        || cp == 0x2028u
        || cp == 0x2029u
        || cp == 0x202Fu
        || cp == 0x205Fu
        || cp == 0x3000u;
}

static size_t sm_utf8_decode_one(const uint8_t *bytes, size_t len, uint32_t *out_cp) {
    if (len == 0) {
        *out_cp = 0;
        return 0;
    }
    uint8_t b0 = bytes[0];
    if (b0 < 0x80u) {
        *out_cp = b0;
        return 1;
    }
    if ((b0 & 0xE0u) == 0xC0u && len >= 2 && (bytes[1] & 0xC0u) == 0x80u) {
        *out_cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(bytes[1] & 0x3Fu);
        return 2;
    }
    if ((b0 & 0xF0u) == 0xE0u && len >= 3
        && (bytes[1] & 0xC0u) == 0x80u && (bytes[2] & 0xC0u) == 0x80u) {
        *out_cp = ((uint32_t)(b0 & 0x0Fu) << 12)
            | ((uint32_t)(bytes[1] & 0x3Fu) << 6)
            | (uint32_t)(bytes[2] & 0x3Fu);
        return 3;
    }
    if ((b0 & 0xF8u) == 0xF0u && len >= 4
        && (bytes[1] & 0xC0u) == 0x80u
        && (bytes[2] & 0xC0u) == 0x80u
        && (bytes[3] & 0xC0u) == 0x80u) {
        *out_cp = ((uint32_t)(b0 & 0x07u) << 18)
            | ((uint32_t)(bytes[1] & 0x3Fu) << 12)
            | ((uint32_t)(bytes[2] & 0x3Fu) << 6)
            | (uint32_t)(bytes[3] & 0x3Fu);
        return 4;
    }
    *out_cp = 0xFFFDu;
    return 1;
}

static void sm_utf8_trim_start(const uint8_t **ptr, size_t *len) {
    const uint8_t *p = *ptr;
    size_t n = *len;
    while (n > 0) {
        uint32_t cp = 0;
        size_t step = sm_utf8_decode_one(p, n, &cp);
        if (step == 0 || !sm_is_unicode_whitespace(cp)) {
            break;
        }
        p += step;
        n -= step;
    }
    *ptr = p;
    *len = n;
}

static size_t sm_utf8_trim_end_len(const uint8_t *p, size_t n) {
    while (n > 0) {
        size_t start = n - 1;
        while (start > 0 && (p[start] & 0xC0u) == 0x80u && (n - start) < 4) {
            start--;
        }
        uint32_t cp = 0;
        size_t step = sm_utf8_decode_one(p + start, n - start, &cp);
        if (step != (n - start) || !sm_is_unicode_whitespace(cp)) {
            break;
        }
        n = start;
    }
    return n;
}

/* Matches oracle `window_memory::normalize_document` (trim, cap 1024 chars, trim_end). */
static void sm_normalize_document_inplace(SmSensitiveStr *s) {
    if (!s->present || s->len == 0 || s->data == NULL) {
        sm_sstr_free(s);
        return;
    }
    const uint8_t *p = (const uint8_t *)s->data;
    size_t n = s->len;
    sm_utf8_trim_start(&p, &n);
    n = sm_utf8_trim_end_len(p, n);
    if (n == 0) {
        sm_sstr_free(s);
        return;
    }
    size_t offset = 0;
    size_t chars = 0;
    while (offset < n && chars < SM_MAX_DOCUMENT_CHARS) {
        uint32_t cp = 0;
        size_t step = sm_utf8_decode_one(p + offset, n - offset, &cp);
        if (step == 0) {
            break;
        }
        offset += step;
        chars++;
    }
    if (offset < n) {
        n = sm_utf8_trim_end_len(p, offset);
    }
    if (n == 0) {
        sm_sstr_free(s);
        return;
    }
    if ((const char *)p != s->data) {
        memmove(s->data, p, n);
    }
    if (n < s->cap) {
        sm_mem_wipe(s->data + n, s->cap - n);
    }
    s->len = n;
    s->present = true;
}

/* ------------------------------------------------------------------------- */
/* AX status formatting & once-per-incarnation title-free diagnostics        */
/* ------------------------------------------------------------------------- */


static void sm_sanitize_ax_token(const char *raw, char *out, size_t out_cap) {
    if (out_cap == 0) {
        return;
    }
    if (raw == NULL) {
        out[0] = '\0';
        return;
    }
    const uint8_t *p = (const uint8_t *)raw;
    size_t n = strlen(raw);
    size_t in_at = 0;
    size_t out_at = 0;
    size_t chars = 0;
    while (in_at < n && chars < SM_MAX_AX_TOKEN_CHARS && out_at + 1 < out_cap) {
        uint32_t cp = 0;
        size_t step = sm_utf8_decode_one(p + in_at, n - in_at, &cp);
        if (step == 0) {
            break;
        }
        bool is_ctrl = cp < 0x20u || (cp >= 0x7Fu && cp <= 0x9Fu);
        if (is_ctrl) {
            out[out_at++] = ' ';
        } else if (out_at + step < out_cap) {
            memcpy(out + out_at, p + in_at, step);
            out_at += step;
        } else {
            break;
        }
        in_at += step;
        chars++;
    }
    out[out_at] = '\0';
}

typedef struct SmDiagEntry {
    SmAppId app;
    char *key;
} SmDiagEntry;

typedef struct SmObserveDiagLog {
    SmDiagEntry entries[SM_MAX_LOGGED_DIAGNOSTICS];
    size_t len;
} SmObserveDiagLog;

static void sm_diag_log_clear(SmObserveDiagLog *log) {
    for (size_t i = 0; i < log->len; i++) {
        free(log->entries[i].key);
        log->entries[i].key = NULL;
    }
    log->len = 0;
}

static bool sm_diag_log_record_once(
    SmObserveDiagLog *log,
    SmAppId app,
    const char *kind,
    const char *detail
) {
    char key[256];
    snprintf(key, sizeof(key), "%s:%s", kind, detail);
    for (size_t i = 0; i < log->len; i++) {
        if (sm_app_id_equal(log->entries[i].app, app)
            && strcmp(log->entries[i].key, key) == 0) {
            return false;
        }
    }
    if (log->len >= SM_MAX_LOGGED_DIAGNOSTICS) {
        sm_diag_log_clear(log);
    }
    char *copy = strdup(key);
    if (copy == NULL) {
        return false;
    }
    log->entries[log->len++] = (SmDiagEntry){ .app = app, .key = copy };
    return true;
}

static pthread_mutex_t g_diag_lock = PTHREAD_MUTEX_INITIALIZER;
static SmObserveDiagLog g_diag_log;

static void sm_log_observe_once(
    SmAppId app,
    const char *bundle_id,
    const char *kind,
    const char *detail
) {
    pthread_mutex_lock(&g_diag_lock);
    bool inserted = sm_diag_log_record_once(&g_diag_log, app, kind, detail);
    pthread_mutex_unlock(&g_diag_lock);

    if (inserted) {
        sm_log("spaceman: observe %s: %s (pid=%d): %s", kind, bundle_id, (int)app.pid, detail);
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
/* Pure window classification (`classify.rs`)                                */
/* ------------------------------------------------------------------------- */

typedef enum SmWindowSubrole {
    SM_SUBROLE_STANDARD = 0,
    SM_SUBROLE_DIALOG = 1,
    SM_SUBROLE_FLOATING = 2,
} SmWindowSubrole;

typedef enum SmTitleButton {
    SM_BTN_ABSENT = 0,
    SM_BTN_DISABLED = 1,
    SM_BTN_ENABLED = 2,
} SmTitleButton;

typedef struct SmTitleBar {
    SmTitleButton fullscreen;
    SmTitleButton zoom;
    SmTitleButton close;
} SmTitleBar;

typedef struct SmDialogHint {
    bool file_panel;
    bool cancel_button;
    bool default_button;
    bool browser_popup;
} SmDialogHint;

typedef struct SmOffscreenDialogTraits {
    int64_t layer;
    bool accessory;
    SmWindowSubrole subrole;
    bool modal;
    SmTitleBar bar;
    SmTitleButton close_enabled;
    SmTitleButton minimize_enabled;
    SmDialogHint hint;
} SmOffscreenDialogTraits;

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

static bool sm_parse_subrole_bytes(const uint8_t *s, size_t len, SmWindowSubrole *out) {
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

static const char *sm_subrole_name(SmWindowSubrole subrole) {
    switch (subrole) {
        case SM_SUBROLE_STANDARD: return "Standard";
        case SM_SUBROLE_DIALOG: return "Dialog";
        case SM_SUBROLE_FLOATING: return "Floating";
    }
    return "Unknown";
}

static const char *sm_button_name(SmTitleButton btn) {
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
    sm_utf8_trim_start(&doc, &doc_len);
    return sm_bytes_starts_with_ascii_ci(doc, doc_len, "devtools://")
        || sm_bytes_starts_with_ascii_ci(doc, doc_len, "chrome-devtools://");
}

static bool sm_is_extension_document(const uint8_t *doc, size_t doc_len) {
    sm_utf8_trim_start(&doc, &doc_len);
    return sm_bytes_starts_with_ascii_ci(doc, doc_len, "chrome-extension://")
        || sm_bytes_starts_with_ascii_ci(doc, doc_len, "extension://");
}

static bool sm_is_file_panel_identifier(const uint8_t *ident, size_t len) {
    return sm_bytes_eq_ascii_ci(ident, len, "open-panel")
        || sm_bytes_eq_ascii_ci(ident, len, "save-panel")
        || sm_bytes_eq_ascii_ci(ident, len, "nsopenpanel")
        || sm_bytes_eq_ascii_ci(ident, len, "nssavepanel");
}

static bool sm_is_chromium_popup(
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

static bool sm_needs_zoom_button(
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

static bool sm_is_ignored(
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

static bool sm_is_dialog(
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

static bool sm_is_rescuable_offscreen_dialog(SmOffscreenDialogTraits traits) {
    if (sm_is_ignored(traits.accessory, traits.subrole, traits.modal, traits.bar, traits.hint)) {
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
/* 16-attribute batched reader (`window_attributes.rs`)                      */
/* ------------------------------------------------------------------------- */

typedef enum SmWinAttr {
    SM_ATTR_ROLE = 0,
    SM_ATTR_SUBROLE,
    SM_ATTR_MINIMIZED,
    SM_ATTR_FULLSCREEN,
    SM_ATTR_POSITION,
    SM_ATTR_SIZE,
    SM_ATTR_FULLSCREEN_BUTTON,
    SM_ATTR_ZOOM_BUTTON,
    SM_ATTR_CLOSE_BUTTON,
    SM_ATTR_MODAL,
    SM_ATTR_TITLE,
    SM_ATTR_DOCUMENT,
    SM_ATTR_IDENTIFIER,
    SM_ATTR_CANCEL_BUTTON,
    SM_ATTR_DEFAULT_BUTTON,
    SM_ATTR_TITLE_UI_ELEMENT,
    SM_ATTR_COUNT = 16,
} SmWinAttr;

static const CFStringRef kAttrNames[SM_ATTR_COUNT] = {
    CFSTR("AXRole"),
    CFSTR("AXSubrole"),
    CFSTR("AXMinimized"),
    CFSTR("AXFullScreen"),
    CFSTR("AXPosition"),
    CFSTR("AXSize"),
    CFSTR("AXFullScreenButton"),
    CFSTR("AXZoomButton"),
    CFSTR("AXCloseButton"),
    CFSTR("AXModal"),
    CFSTR("AXTitle"),
    CFSTR("AXDocument"),
    CFSTR("AXIdentifier"),
    CFSTR("AXCancelButton"),
    CFSTR("AXDefaultButton"),
    CFSTR("AXTitleUIElement"),
};

static CFArrayRef sm_attr_name_array(void) {
    static dispatch_once_t once;
    static CFArrayRef array = NULL;
    dispatch_once(&once, ^{
        array = CFArrayCreate(
            kCFAllocatorDefault,
            (const void **)kAttrNames,
            (CFIndex)SM_ATTR_COUNT,
            &kCFTypeArrayCallBacks
        );
    });
    return array;
}

typedef enum SmAttrsMode {
    SM_ATTRS_BATCH = 0,
    SM_ATTRS_FAILED = 1,
    SM_ATTRS_SINGLE = 2,
} SmAttrsMode;

typedef struct SmWindowAttrs {
    AXUIElementRef element;
    SmAttrsMode mode;
    CFArrayRef batch; /* +1 retained when mode == SM_ATTRS_BATCH */
    AXError failed_err;
} SmWindowAttrs;

static void sm_attrs_read(SmWindowAttrs *attrs, AXUIElementRef element) {
    attrs->element = element;
    attrs->batch = NULL;
    attrs->failed_err = kAXErrorSuccess;
    CFArrayRef names = sm_attr_name_array();
    if (names == NULL) {
        attrs->mode = SM_ATTRS_SINGLE;
        return;
    }
    CFArrayRef raw = NULL;
    AXError err = AXUIElementCopyMultipleAttributeValues(element, names, 0, &raw);
    if (err == kAXErrorCannotComplete) {
        if (raw != NULL) {
            CFRelease(raw);
        }
        attrs->mode = SM_ATTRS_FAILED;
        attrs->failed_err = err;
        return;
    }
    if (err != kAXErrorSuccess || raw == NULL) {
        if (raw != NULL) {
            CFRelease(raw);
        }
        attrs->mode = SM_ATTRS_SINGLE;
        return;
    }
    if (CFArrayGetCount(raw) != (CFIndex)SM_ATTR_COUNT) {
        CFRelease(raw);
        attrs->mode = SM_ATTRS_SINGLE;
        return;
    }
    attrs->mode = SM_ATTRS_BATCH;
    attrs->batch = raw;
}

static void sm_attrs_free(SmWindowAttrs *attrs) {
    if (attrs->batch != NULL) {
        CFRelease(attrs->batch);
        attrs->batch = NULL;
    }
}

/* Returns a +1 retained `CFTypeRef` matching `expected_type`, or NULL with `*out_err` set. */
static CFTypeRef sm_attrs_copy_typed(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    CFTypeID expected_type,
    AXError *out_err
) {
    CFTypeRef value = NULL;
    if (attrs->mode == SM_ATTRS_FAILED) {
        *out_err = attrs->failed_err;
        return NULL;
    }
    if (attrs->mode == SM_ATTRS_SINGLE) {
        value = sm_ax_copy_attr(attrs->element, kAttrNames[which], out_err);
        if (value == NULL) {
            return NULL;
        }
        if (CFGetTypeID(value) != expected_type) {
            CFRelease(value);
            *out_err = kAXErrorIllegalArgument;
            return NULL;
        }
        *out_err = kAXErrorSuccess;
        return value;
    }

    const void *raw = CFArrayGetValueAtIndex(attrs->batch, (CFIndex)which);
    if (raw == NULL || CFGetTypeID((CFTypeRef)raw) == CFNullGetTypeID()) {
        *out_err = kAXErrorNoValue;
        return NULL;
    }
    CFTypeRef item = (CFTypeRef)raw;
    if (CFGetTypeID(item) == AXValueGetTypeID()
        && AXValueGetType((AXValueRef)item) == kAXValueTypeAXError) {
        AXError embedded = kAXErrorSuccess;
        Boolean decoded = AXValueGetValue((AXValueRef)item, kAXValueTypeAXError, &embedded);
        *out_err = (decoded && embedded != kAXErrorSuccess) ? embedded : kAXErrorFailure;
        return NULL;
    }
    if (CFGetTypeID(item) != expected_type) {
        *out_err = kAXErrorIllegalArgument;
        return NULL;
    }
    *out_err = kAXErrorSuccess;
    return CFRetain(item);
}

static bool sm_attrs_optional_bool(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    bool *out_val,
    AXError *out_err
) {
    *out_val = false;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_attrs_copy_typed(attrs, which, CFBooleanGetTypeID(), &err);
    if (raw == NULL) {
        if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) {
            *out_err = kAXErrorSuccess;
            return true;
        }
        *out_err = err;
        return false;
    }
    *out_val = CFBooleanGetValue((CFBooleanRef)raw) != 0;
    CFRelease(raw);
    *out_err = kAXErrorSuccess;
    return true;
}

static bool sm_attrs_is_settable(
    const SmWindowAttrs *attrs,
    CFStringRef name,
    AXError *out_err
) {
    if (attrs->mode == SM_ATTRS_FAILED) {
        *out_err = attrs->failed_err;
        return false;
    }
    return sm_ax_is_settable(attrs->element, name, out_err);
}

/* Returns true if `out_err == kAXErrorSuccess`; `*out_has_frame` indicates whether both
 * `AXValue`s decoded cleanly. */
static bool sm_attrs_frame_result(
    const SmWindowAttrs *attrs,
    bool *out_has_frame,
    SmRect *out_frame,
    AXError *out_err
) {
    *out_has_frame = false;
    AXError err = kAXErrorSuccess;
    CFTypeRef pos_raw = sm_attrs_copy_typed(attrs, SM_ATTR_POSITION, AXValueGetTypeID(), &err);
    if (pos_raw == NULL) {
        *out_err = err;
        return false;
    }
    CGPoint pos = CGPointZero;
    bool pos_ok = AXValueGetValue((AXValueRef)pos_raw, kAXValueTypeCGPoint, &pos) != 0;
    CFRelease(pos_raw);
    if (!pos_ok) {
        *out_err = kAXErrorSuccess;
        return true;
    }

    CFTypeRef size_raw = sm_attrs_copy_typed(attrs, SM_ATTR_SIZE, AXValueGetTypeID(), &err);
    if (size_raw == NULL) {
        *out_err = err;
        return false;
    }
    CGSize size = CGSizeZero;
    bool size_ok = AXValueGetValue((AXValueRef)size_raw, kAXValueTypeCGSize, &size) != 0;
    CFRelease(size_raw);
    if (!size_ok) {
        *out_err = kAXErrorSuccess;
        return true;
    }

    out_frame->x = sm_round_i32(pos.x);
    out_frame->y = sm_round_i32(pos.y);
    out_frame->width = sm_round_i32(size.width);
    out_frame->height = sm_round_i32(size.height);
    *out_has_frame = true;
    *out_err = kAXErrorSuccess;
    return true;
}

static bool sm_attrs_optional_typed(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    CFTypeID expected_type,
    CFTypeRef *out_val,
    AXError *out_transient
) {
    *out_val = NULL;
    *out_transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_attrs_copy_typed(attrs, which, expected_type, &err);
    if (raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            *out_transient = err;
            return false;
        }
        return true;
    }
    *out_val = raw;
    return true;
}

static bool sm_present_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
) {
    CFTypeRef raw = NULL;
    if (!sm_attrs_optional_typed(attrs, which, AXUIElementGetTypeID(), &raw, out_transient)) {
        return false;
    }
    if (raw != NULL) {
        CFRelease(raw);
        *out_btn = SM_BTN_ENABLED;
    } else {
        *out_btn = SM_BTN_ABSENT;
    }
    return true;
}

static bool sm_title_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
) {
    CFTypeRef raw = NULL;
    if (!sm_attrs_optional_typed(attrs, which, AXUIElementGetTypeID(), &raw, out_transient)) {
        return false;
    }
    if (raw == NULL) {
        *out_btn = SM_BTN_ABSENT;
        return true;
    }
    AXUIElementRef btn = (AXUIElementRef)raw;
    sm_ax_set_timeout(btn, SM_AX_TIMEOUT_DEFAULT_SEC);
    bool enabled = false;
    AXError err = kAXErrorSuccess;
    bool ok = sm_ax_optional_bool(btn, CFSTR("AXEnabled"), &enabled, &err);
    CFRelease(btn);
    if (!ok && sm_is_transient_ax_error(err)) {
        *out_transient = err;
        return false;
    }
    *out_btn = (ok && enabled) ? SM_BTN_ENABLED : SM_BTN_DISABLED;
    return true;
}

static bool sm_element_button_result(
    AXUIElementRef window,
    CFStringRef name,
    SmTitleButton *out_btn,
    AXError *out_transient
) {
    *out_transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(window, name, &err);
    if (raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            *out_transient = err;
            return false;
        }
        *out_btn = SM_BTN_ABSENT;
        return true;
    }
    if (CFGetTypeID(raw) != AXUIElementGetTypeID()) {
        CFRelease(raw);
        *out_btn = SM_BTN_ABSENT;
        return true;
    }
    AXUIElementRef btn = (AXUIElementRef)raw;
    sm_ax_set_timeout(btn, SM_AX_TIMEOUT_DEFAULT_SEC);
    bool enabled = false;
    bool ok = sm_ax_optional_bool(btn, CFSTR("AXEnabled"), &enabled, &err);
    CFRelease(btn);
    if (!ok && sm_is_transient_ax_error(err)) {
        *out_transient = err;
        return false;
    }
    *out_btn = (ok && enabled) ? SM_BTN_ENABLED : SM_BTN_DISABLED;
    return true;
}

static SmTitleButton sm_present_button(const SmWindowAttrs *attrs, SmWinAttr which) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_attrs_copy_typed(attrs, which, AXUIElementGetTypeID(), &err);
    if (raw == NULL) {
        return SM_BTN_ABSENT;
    }
    CFRelease(raw);
    return SM_BTN_ENABLED;
}

static SmTitleButton sm_title_button(const SmWindowAttrs *attrs, SmWinAttr which) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_attrs_copy_typed(attrs, which, AXUIElementGetTypeID(), &err);
    if (raw == NULL) {
        return SM_BTN_ABSENT;
    }
    AXUIElementRef btn = (AXUIElementRef)raw;
    sm_ax_set_timeout(btn, SM_AX_TIMEOUT_DEFAULT_SEC);
    bool enabled = false;
    bool ok = sm_ax_optional_bool(btn, CFSTR("AXEnabled"), &enabled, &err);
    CFRelease(btn);
    return (ok && enabled) ? SM_BTN_ENABLED : SM_BTN_DISABLED;
}

static bool sm_loggable_ignored_frame(const SmWindowAttrs *attrs, SmRect output) {
    bool minimized = false;
    bool fullscreen = false;
    AXError err = kAXErrorSuccess;
    if ((sm_attrs_optional_bool(attrs, SM_ATTR_MINIMIZED, &minimized, &err) && minimized)
        || (sm_attrs_optional_bool(attrs, SM_ATTR_FULLSCREEN, &fullscreen, &err) && fullscreen)) {
        return false;
    }
    bool has_frame = false;
    SmRect frame = { 0, 0, 0, 0 };
    if (!sm_attrs_frame_result(attrs, &has_frame, &frame, &err) || !has_frame) {
        return false;
    }
    return frame.width >= SM_MIN_MANAGEABLE_DIM
        && frame.height >= SM_MIN_MANAGEABLE_DIM
        && sm_rect_contains_center(output, frame);
}

/* Whether an `AXWindows` / `AXFocusedWindow` element whose `_AXUIElementGetWindow` call failed can
 * be skipped without marking the entire application `Unavailable` (#998).
 * Transient errors (`CannotComplete`, `APIDisabled`, `Failure` on role/subrole) and non-minimized
 * `AXWindow` + `AXStandardWindow` elements stay `Unavailable` so incomplete observations never
 * prove absence. */
static bool sm_should_skip_missing_window_id(
    AXError wid_err,
    AXError role_err,
    const char *role,
    AXError subrole_err,
    const char *subrole,
    AXError minimized_err,
    bool minimized
) {
    if (wid_err == kAXErrorInvalidUIElement) {
        return true;
    }
    if (wid_err == kAXErrorCannotComplete || wid_err == kAXErrorAPIDisabled) {
        return false;
    }
    if (role_err == kAXErrorSuccess && role != NULL) {
        if (strcmp(role, "AXWindow") != 0) {
            return true;
        }
    } else if (role_err == kAXErrorInvalidUIElement
               || role_err == kAXErrorNoValue
               || role_err == kAXErrorAttributeUnsupported) {
        return true;
    } else {
        return false;
    }
    if (subrole_err == kAXErrorSuccess && subrole != NULL) {
        if (strcmp(subrole, "AXStandardWindow") == 0) {
            return minimized_err == kAXErrorSuccess && minimized;
        }
        return true;
    }
    return subrole_err == kAXErrorInvalidUIElement
        || subrole_err == kAXErrorNoValue
        || subrole_err == kAXErrorAttributeUnsupported;
}

static void sm_format_ax_token_result(
    bool was_read,
    AXError err,
    const char *value,
    char *out,
    size_t out_cap
) {
    if (!was_read) {
        snprintf(out, out_cap, "unread");
        return;
    }
    if (err == kAXErrorSuccess && value != NULL) {
        sm_sanitize_ax_token(value, out, out_cap);
        return;
    }
    char code_buf[32];
    snprintf(out, out_cap, "%s", sm_ax_status_name(err, code_buf, sizeof(code_buf)));
}

static AXError sm_obs_copy_string_attr(
    AXUIElementRef element,
    CFStringRef attr,
    SmSensitiveStr *out
) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(element, attr, &err);
    if (raw == NULL) {
        return err != kAXErrorSuccess ? err : kAXErrorNoValue;
    }
    if (CFGetTypeID(raw) != CFStringGetTypeID()) {
        CFRelease(raw);
        return kAXErrorIllegalArgument;
    }
    bool ok = sm_cfstr_to_sstr((CFStringRef)raw, out);
    CFRelease(raw);
    return ok ? kAXErrorSuccess : kAXErrorFailure;
}

/* Returns true when an element lacking a `CGWindowID` may be skipped, or false after writing a
 * title-free diagnostic string (using `status=` rather than `error=` for Recovery.swift) into
 * `reason` when the app must stay `Unavailable` (#998). */
static bool sm_check_missing_window_id(
    AXUIElementRef element,
    AXError wid_err,
    char *reason,
    size_t reason_cap
) {
    if (wid_err == kAXErrorInvalidUIElement) {
        return true;
    }
    char wid_buf[32];
    if (sm_is_transient_ax_error(wid_err)) {
        snprintf(reason, reason_cap,
                 "physical window ID unavailable (status=%s, AXRole=unread, AXSubrole=unread)",
                 sm_ax_status_name(wid_err, wid_buf, sizeof(wid_buf)));
        return false;
    }
    SmSensitiveStr role_s;
    SmSensitiveStr sub_s;
    sm_sstr_init(&role_s);
    sm_sstr_init(&sub_s);

    AXError role_err = sm_obs_copy_string_attr(element, CFSTR("AXRole"), &role_s);
    const char *role = (role_err == kAXErrorSuccess)
        ? (role_s.data != NULL ? role_s.data : "")
        : NULL;

    bool sub_read = false;
    AXError sub_err = kAXErrorFailure;
    const char *subrole = NULL;
    if (role != NULL && strcmp(role, "AXWindow") == 0) {
        sub_read = true;
        sub_err = sm_obs_copy_string_attr(element, CFSTR("AXSubrole"), &sub_s);
        if (sub_err == kAXErrorSuccess) {
            subrole = sub_s.data != NULL ? sub_s.data : "";
        }
    }

    bool minimized = false;
    AXError min_err = kAXErrorSuccess;
    if (subrole != NULL && strcmp(subrole, "AXStandardWindow") == 0) {
        if (!sm_ax_optional_bool(element, CFSTR("AXMinimized"), &minimized, &min_err)
            && min_err == kAXErrorSuccess) {
            min_err = kAXErrorFailure;
        }
    }

    bool skip = sm_should_skip_missing_window_id(
        wid_err, role_err, role, sub_err, subrole, min_err, minimized);
    if (!skip) {
        char role_tok[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
        char sub_tok[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
        sm_format_ax_token_result(true, role_err, role, role_tok, sizeof(role_tok));
        sm_format_ax_token_result(sub_read, sub_err, subrole, sub_tok, sizeof(sub_tok));
        snprintf(reason, reason_cap,
                 "physical window ID unavailable (status=%s, AXRole=%s, AXSubrole=%s)",
                 sm_ax_status_name(wid_err, wid_buf, sizeof(wid_buf)),
                 role_tok, sub_tok);
    }
    sm_sstr_free(&sub_s);
    sm_sstr_free(&role_s);
    return skip;
}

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
    return sm_parse_subrole_bytes((const uint8_t *)subrole, strlen(subrole), &parsed);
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
    sm_log_observe_once(app, bundle_id, "modal-reject", detail);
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
    sm_attrs_read(&attrs, window);
    SmSensitiveStr doc;
    sm_sstr_init(&doc);
    bool result = false;
    AXError transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;

    CFTypeRef role_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_ROLE, CFStringGetTypeID(), &err);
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
        sm_sstr_init(&role_s);
        (void)sm_cfstr_to_sstr((CFStringRef)role_raw, &role_s);
        char safe[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
        sm_sanitize_ax_token(role_s.data != NULL ? role_s.data : "", safe, sizeof(safe));
        sm_sstr_free(&role_s);
        char reason[SM_MAX_AX_TOKEN_CHARS * 4u + 32u];
        snprintf(reason, sizeof(reason), "AXRole=%s", safe);
        sm_log_modal_reject(id, bid, layer, true, reason);
    }
    CFRelease(role_raw);
    if (!is_window) {
        goto done;
    }

    SmSensitiveStr sub_str;
    sm_sstr_init(&sub_str);
    bool has_subrole = false;
    CFTypeRef sub_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_SUBROLE, CFStringGetTypeID(), &err);
    if (sub_raw == NULL) {
        if (sm_is_transient_ax_error(err)) {
            sm_log_modal_reject_status(id, bid, layer, is_focused, "AXSubrole", err);
            transient = err;
            goto done;
        }
    } else {
        has_subrole = sm_cfstr_to_sstr((CFStringRef)sub_raw, &sub_str);
        CFRelease(sub_raw);
    }
    const char *raw_subrole = has_subrole ? (sub_str.data != NULL ? sub_str.data : "") : NULL;
    SmWindowSubrole subrole = SM_SUBROLE_STANDARD;
    bool parsed = has_subrole
        && sm_parse_subrole_bytes((const uint8_t *)sub_str.data, sub_str.len, &subrole);
    if (is_focused) {
        if (!sm_is_rescuable_focused_offscreen_window(layer, raw_subrole)) {
            char safe[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
            if (raw_subrole != NULL) {
                sm_sanitize_ax_token(raw_subrole, safe, sizeof(safe));
            } else {
                snprintf(safe, sizeof(safe), "none");
            }
            char reason[SM_MAX_AX_TOKEN_CHARS * 4u + 32u];
            snprintf(reason, sizeof(reason), "AXSubrole=%s", safe);
            sm_log_modal_reject(id, bid, layer, true, reason);
            sm_sstr_free(&sub_str);
            goto done;
        }
    } else if (!parsed) {
        sm_sstr_free(&sub_str);
        goto done;
    }
    sm_sstr_free(&sub_str);

    bool minimized = false;
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_MINIMIZED, &minimized, &err)
        && sm_is_transient_ax_error(err)) {
        sm_log_modal_reject_status(id, bid, layer, is_focused, "AXMinimized", err);
        transient = err;
        goto done;
    }
    bool fullscreen_native = false;
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_FULLSCREEN, &fullscreen_native, &err)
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
    if (!sm_attrs_frame_result(&attrs, &has_frame, &frame, &err)) {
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

    bool pos_settable = sm_attrs_is_settable(&attrs, CFSTR("AXPosition"), &err);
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
    if (!sm_attrs_optional_typed(&attrs, SM_ATTR_DOCUMENT, CFStringGetTypeID(), &doc_raw, &transient)) {
        goto done;
    }
    if (doc_raw != NULL) {
        (void)sm_cfstr_to_sstr((CFStringRef)doc_raw, &doc);
        CFRelease(doc_raw);
        sm_normalize_document_inplace(&doc);
    }

    bool modal = false;
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_MODAL, &modal, &err)
        && sm_is_transient_ax_error(err)) {
        transient = err;
        goto done;
    }

    SmDialogHint hint = { false, false, false, false };
    CFTypeRef ident_raw = NULL;
    if (!sm_attrs_optional_typed(
            &attrs, SM_ATTR_IDENTIFIER, CFStringGetTypeID(), &ident_raw, &transient)) {
        goto done;
    }
    if (ident_raw != NULL) {
        SmSensitiveStr ident;
        sm_sstr_init(&ident);
        if (sm_cfstr_to_sstr((CFStringRef)ident_raw, &ident)) {
            hint.file_panel = sm_is_file_panel_identifier((const uint8_t *)ident.data, ident.len);
        }
        sm_sstr_free(&ident);
        CFRelease(ident_raw);
    }

    CFTypeRef cancel_raw = NULL;
    if (!sm_attrs_optional_typed(
            &attrs, SM_ATTR_CANCEL_BUTTON, AXUIElementGetTypeID(), &cancel_raw, &transient)) {
        goto done;
    }
    if (cancel_raw != NULL) {
        hint.cancel_button = true;
        CFRelease(cancel_raw);
    }

    CFTypeRef default_raw = NULL;
    if (!sm_attrs_optional_typed(
            &attrs, SM_ATTR_DEFAULT_BUTTON, AXUIElementGetTypeID(), &default_raw, &transient)) {
        goto done;
    }
    if (default_raw != NULL) {
        hint.default_button = true;
        CFRelease(default_raw);
    }

    CFTypeRef title_ui_raw = NULL;
    if (!sm_attrs_optional_typed(
            &attrs, SM_ATTR_TITLE_UI_ELEMENT, AXUIElementGetTypeID(), &title_ui_raw, &transient)) {
        goto done;
    }
    bool has_title_ui = title_ui_raw != NULL;
    if (title_ui_raw != NULL) {
        CFRelease(title_ui_raw);
    }
    hint.browser_popup = sm_is_chromium_popup(
        (const uint8_t *)bid, bid_len, has_title_ui,
        doc.present, (const uint8_t *)doc.data, doc.len);

    SmTitleButton close_enabled = SM_BTN_ABSENT;
    if (!sm_title_button_result(&attrs, SM_ATTR_CLOSE_BUTTON, &close_enabled, &transient)) {
        goto done;
    }
    SmTitleButton close_btn = close_enabled;
    if (subrole == SM_SUBROLE_STANDARD) {
        if (!sm_present_button_result(&attrs, SM_ATTR_CLOSE_BUTTON, &close_btn, &transient)) {
            goto done;
        }
    }
    SmTitleButton fullscreen_btn = SM_BTN_ABSENT;
    if (accessory) {
        if (!sm_title_button_result(
                &attrs, SM_ATTR_FULLSCREEN_BUTTON, &fullscreen_btn, &transient)) {
            goto done;
        }
    } else {
        if (!sm_present_button_result(
                &attrs, SM_ATTR_FULLSCREEN_BUTTON, &fullscreen_btn, &transient)) {
            goto done;
        }
    }
    SmTitleButton zoom_btn = SM_BTN_ABSENT;
    SmTitleButton minimize_btn = SM_BTN_ABSENT;
    if (layer == SM_LAYER_FLOATING && !accessory && subrole == SM_SUBROLE_STANDARD) {
        if (!sm_title_button_result(&attrs, SM_ATTR_ZOOM_BUTTON, &zoom_btn, &transient)) {
            goto done;
        }
        if (!sm_element_button_result(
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
    result = sm_is_rescuable_offscreen_dialog(traits);

done:
    sm_sstr_free(&doc);
    sm_attrs_free(&attrs);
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
    sm_attrs_read(&attrs, window);
    SmSensitiveStr doc;
    sm_sstr_init(&doc);
    SmSensitiveStr title;
    sm_sstr_init(&title);
    SmWinObsKind kind = SM_WIN_OBS_IGNORED;
    char code_buf[32];
    AXError err = kAXErrorSuccess;

    CFTypeRef role_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_ROLE, CFStringGetTypeID(), &err);
    if (role_raw == NULL) {
        if (reason != NULL && reason_cap > 0) {
            snprintf(reason, reason_cap, "AXRole: %s",
                     sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        }
        kind = SM_WIN_OBS_FAILED;
        goto done;
    }
    if (CFStringCompare((CFStringRef)role_raw, CFSTR("AXWindow"), 0) != kCFCompareEqualTo) {
        if (regular && sm_loggable_ignored_frame(&attrs, output)) {
            SmSensitiveStr role_s;
            sm_sstr_init(&role_s);
            if (sm_cfstr_to_sstr((CFStringRef)role_raw, &role_s)) {
                char safe[SM_MAX_AX_TOKEN_CHARS * 4 + 1];
                char detail[sizeof(safe) + 16];
                sm_sanitize_ax_token(role_s.data != NULL ? role_s.data : "", safe, sizeof(safe));
                snprintf(detail, sizeof(detail), "AXRole=%s", safe);
                sm_log_observe_once(app_id, bundle_id, "ignored", detail);
            }
            sm_sstr_free(&role_s);
        }
        CFRelease(role_raw);
        goto done;
    }
    CFRelease(role_raw);

    SmWindowSubrole subrole = SM_SUBROLE_STANDARD;
    CFTypeRef sub_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_SUBROLE, CFStringGetTypeID(), &err);
    if (sub_raw == NULL) {
        if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) {
            if (regular && sm_loggable_ignored_frame(&attrs, output)) {
                char detail[64];
                snprintf(detail, sizeof(detail), "AXSubrole=%s",
                         sm_ax_status_name(err, code_buf, sizeof(code_buf)));
                sm_log_observe_once(app_id, bundle_id, "ignored", detail);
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
        sm_sstr_init(&sub_s);
        bool ok = sm_cfstr_to_sstr((CFStringRef)sub_raw, &sub_s);
        CFRelease(sub_raw);
        bool parsed = ok && sm_parse_subrole_bytes((const uint8_t *)sub_s.data, sub_s.len, &subrole);
        if (!parsed) {
            if (regular && sm_loggable_ignored_frame(&attrs, output)) {
                char safe[SM_MAX_AX_TOKEN_CHARS * 4 + 1];
                char detail[sizeof(safe) + 16];
                sm_sanitize_ax_token(sub_s.data != NULL ? sub_s.data : "", safe, sizeof(safe));
                snprintf(detail, sizeof(detail), "AXSubrole=%s", safe);
                sm_log_observe_once(app_id, bundle_id, "ignored", detail);
            }
            sm_sstr_free(&sub_s);
            goto done;
        }
        sm_sstr_free(&sub_s);
    }

    bool minimized = false;
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_MINIMIZED, &minimized, &err)) {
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
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_FULLSCREEN, &fullscreen_native, &err)) {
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
    if (!sm_attrs_frame_result(&attrs, &has_frame, &frame, &err)) {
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

    bool pos_settable = sm_attrs_is_settable(&attrs, CFSTR("AXPosition"), &err);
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
            sm_log_observe_once(app_id, bundle_id, "ignored", "AXPosition not settable");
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

    CFTypeRef doc_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_DOCUMENT, CFStringGetTypeID(), &err);
    if (doc_raw != NULL) {
        (void)sm_cfstr_to_sstr((CFStringRef)doc_raw, &doc);
        CFRelease(doc_raw);
        sm_normalize_document_inplace(&doc);
    }

    bool modal = false;
    if (!sm_attrs_optional_bool(&attrs, SM_ATTR_MODAL, &modal, &err)) {
        modal = false;
    }

    SmDialogHint hint = { false, false, false, false };
    CFTypeRef ident_raw =
        sm_attrs_copy_typed(&attrs, SM_ATTR_IDENTIFIER, CFStringGetTypeID(), &err);
    if (ident_raw != NULL) {
        SmSensitiveStr ident;
        sm_sstr_init(&ident);
        if (sm_cfstr_to_sstr((CFStringRef)ident_raw, &ident)) {
            hint.file_panel = sm_is_file_panel_identifier((const uint8_t *)ident.data, ident.len);
        }
        sm_sstr_free(&ident);
        CFRelease(ident_raw);
    }
    CFTypeRef cancel_raw =
        sm_attrs_copy_typed(&attrs, SM_ATTR_CANCEL_BUTTON, AXUIElementGetTypeID(), &err);
    if (cancel_raw != NULL) {
        hint.cancel_button = true;
        CFRelease(cancel_raw);
    }
    CFTypeRef default_raw =
        sm_attrs_copy_typed(&attrs, SM_ATTR_DEFAULT_BUTTON, AXUIElementGetTypeID(), &err);
    if (default_raw != NULL) {
        hint.default_button = true;
        CFRelease(default_raw);
    }
    CFTypeRef title_ui_raw =
        sm_attrs_copy_typed(&attrs, SM_ATTR_TITLE_UI_ELEMENT, AXUIElementGetTypeID(), &err);
    bool has_title_ui = title_ui_raw != NULL;
    if (title_ui_raw != NULL) {
        CFRelease(title_ui_raw);
    }
    hint.browser_popup = sm_is_chromium_popup(
        (const uint8_t *)bundle_id, strlen(bundle_id), has_title_ui,
        doc.present, (const uint8_t *)doc.data, doc.len);

    SmTitleButton close_btn = (subrole == SM_SUBROLE_STANDARD)
        ? sm_present_button(&attrs, SM_ATTR_CLOSE_BUTTON)
        : sm_title_button(&attrs, SM_ATTR_CLOSE_BUTTON);
    SmTitleButton fullscreen_btn = accessory
        ? sm_title_button(&attrs, SM_ATTR_FULLSCREEN_BUTTON)
        : sm_present_button(&attrs, SM_ATTR_FULLSCREEN_BUTTON);
    SmTitleBar bar = {
        .fullscreen = fullscreen_btn,
        .zoom = SM_BTN_ABSENT,
        .close = close_btn,
    };

    if (sm_is_ignored(accessory, subrole, modal, bar, hint)) {
        if (regular) {
            char detail[160];
            snprintf(detail, sizeof(detail),
                     "classified ignored (subrole=%s, modal=%s, close=%s, fullscreen=%s)",
                     sm_subrole_name(subrole),
                     modal ? "true" : "false",
                     sm_button_name(bar.close),
                     sm_button_name(bar.fullscreen));
            sm_log_observe_once(app_id, bundle_id, "ignored", detail);
        }
        goto done;
    }

    if (sm_needs_zoom_button(accessory, subrole, modal, bar, hint)) {
        bar.zoom = sm_title_button(&attrs, SM_ATTR_ZOOM_BUTTON);
    }
    bool dialog = sm_is_dialog(accessory, subrole, modal, bar, hint);
    bool resizable = false;
    if (!dialog) {
        resizable = sm_attrs_is_settable(&attrs, CFSTR("AXSize"), &err);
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
        CFTypeRef title_raw = sm_attrs_copy_typed(&attrs, SM_ATTR_TITLE, CFStringGetTypeID(), &err);
        if (title_raw != NULL) {
            (void)sm_cfstr_to_sstr((CFStringRef)title_raw, &title);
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
    sm_sstr_free(&title);
    sm_sstr_free(&doc);
    sm_attrs_free(&attrs);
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
        sm_log_observe_once(last_app_id, bundle_id != NULL ? bundle_id : "unknown",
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
        sm_log_observe_once(app_id, bundle_id, "unavailable", reason);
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
            sm_log_observe_once(app_id, bundle_id, "unavailable", reason);
            sm_emit_unavailable(out_buf, app_id, reason);
            return true;
        }
        focused_el = (AXUIElementRef)focused_raw;
    } else if (err != kAXErrorNoValue && err != kAXErrorAttributeUnsupported) {
        CFRelease(windows);
        snprintf(reason, sizeof(reason), "AXFocusedWindow: %s",
                 sm_ax_status_name(err, code_buf, sizeof(code_buf)));
        sm_log_observe_once(app_id, bundle_id, "unavailable", reason);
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
            if (sm_check_missing_window_id(el, wid_err, reason, sizeof(reason))) {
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
        sm_log_observe_once(app_id, bundle_id, "unavailable", reason);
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
        sm_log_observe_once(app_id, bundle_id, "ignored", detail);
    }

    if (focused_el != NULL) {
        CFRelease(focused_el);
    }
    CFRelease(windows);

    if (app_id.launched_at == 0 && observed_count > 0) {
        sm_buf_free(&win_buf);
        const char *msg = "application launch date is unavailable";
        sm_log_observe_once(app_id, bundle_id, "unavailable", msg);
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
/* Window rule probe (sensitive)                                             */
/* ------------------------------------------------------------------------- */

static int32_t sm_interpret_ax_title(CFTypeRef raw, AXError err, SmSensitiveStr *out_title) {
    if (raw == NULL) {
        if (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported) {
            return SM_ATTEMPT_OK;
        }
        return SM_ATTEMPT_UNAVAILABLE;
    }
    if (CFGetTypeID(raw) != CFStringGetTypeID()) {
        return SM_ATTEMPT_UNAVAILABLE;
    }
    return sm_cfstr_to_sstr((CFStringRef)raw, out_title) ? SM_ATTEMPT_OK : SM_ATTEMPT_UNAVAILABLE;
}

static int32_t sm_probe_title_attempt(AXUIElementRef window, void *context) {
    SmSensitiveStr *out_title = (SmSensitiveStr *)context;
    sm_sstr_free(out_title);
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_ax_copy_attr(window, CFSTR("AXTitle"), &err);
    int32_t rc = sm_interpret_ax_title(raw, err, out_title);
    if (raw != NULL) {
        CFRelease(raw);
    }
    return rc;
}

int32_t spaceman_mac_window_rule_probe(
    const SmWindowId *window,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (window == NULL || out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;
    @autoreleasepool {
        SmAppId app_id = { .launched_at = window->launched_at, .pid = window->pid, .reserved = 0 };
        NSRunningApplication *running = sm_running_app_for_id(app_id);
        NSString *bundle_ns = running.bundleIdentifier;
        const char *bundle_id = bundle_ns != nil ? bundle_ns.UTF8String : NULL;
        if (bundle_id == NULL) {
            return SM_ERR_NOT_FOUND;
        }

        SmSensitiveStr title;
        sm_sstr_init(&title);
        int32_t status = sm_with_managed_window_attempt(*window, sm_probe_title_attempt, &title, NULL);
        bool resolved = (status == SM_OK);

        SmBuf *buf = sm_pending_begin(true);
        if (buf == NULL) {
            sm_sstr_free(&title);
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_WINDOW_RULE_PROBE);
        sm_buf_put_cstr(buf, bundle_id);
        sm_buf_put_u8(buf, resolved ? 1u : 0u);
        sm_buf_put_opt_str(buf, title.data, title.len, resolved && title.present);
        sm_sstr_free(&title);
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
    bool file_panel = has_ident && sm_is_file_panel_identifier(ident_ptr, (size_t)ident_len);
    bool popup = sm_is_chromium_popup(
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
    if (!sm_parse_subrole_bytes(sub_ptr, (size_t)sub_len, &subrole)) {
        return bits;
    }
    bits |= (1u << 0);
    bool accessory = accessory_u8 != 0;
    bool modal = modal_u8 != 0;
    if (sm_is_ignored(accessory, subrole, modal, bar, hint)) {
        bits |= (1u << 1);
    }
    if (sm_is_dialog(accessory, subrole, modal, bar, hint)) {
        bits |= (1u << 2);
    }
    if (sm_needs_zoom_button(accessory, subrole, modal, bar, hint)) {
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
    if (sm_is_rescuable_offscreen_dialog(traits)) {
        bits |= (1u << 4);
    }
    return bits;
}

SM_TEST_HOOK int32_t spaceman_mac_test_observe_pure(
    uint8_t mode,
    const uint8_t *input,
    uint64_t input_len,
    uint8_t *out,
    uint64_t out_cap,
    uint32_t *out_info,
    uint64_t out_info_cap
) {
    if (out_info == NULL) {
        return SM_ERR_INVALID;
    }
    if (out_info_cap < 5u) {
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    memset(out_info, 0, 5u * sizeof(uint32_t));

    if (mode == 0u) {
        if ((input_len > 0u && input == NULL) || input_len > 4096u) {
            return SM_ERR_INVALID;
        }
        char *raw = (char *)calloc((size_t)input_len + 1u, 1u);
        if (raw == NULL) {
            return SM_ERR_FAILED;
        }
        if (input_len > 0u) {
            memcpy(raw, input, (size_t)input_len);
        }
        raw[input_len] = '\0';
        char safe[SM_MAX_AX_TOKEN_CHARS * 4u + 1u];
        sm_sanitize_ax_token(raw, safe, sizeof(safe));
        free(raw);
        size_t len = strlen(safe);
        out_info[0] = (uint32_t)len;
        out_info[1] = (uint32_t)SM_MAX_AX_TOKEN_CHARS;
        if ((uint64_t)len > out_cap) {
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (len > 0u) {
            if (out == NULL) {
                return SM_ERR_INVALID;
            }
            memcpy(out, safe, len);
        }
        return SM_OK;
    }

    if (mode == 1u) {
        SmObserveDiagLog *log = (SmObserveDiagLog *)calloc(1u, sizeof(SmObserveDiagLog));
        if (log == NULL) {
            return SM_ERR_FAILED;
        }
        SmAppId app1 = { .launched_at = 1u, .pid = 10, .reserved = 0 };
        SmAppId app2 = { .launched_at = 2u, .pid = 10, .reserved = 0 };
        uint32_t mask = 0u;
        if (sm_diag_log_record_once(log, app1, "ignored", "AXSubrole=AXUnknown")) {
            mask |= (1u << 0);
        }
        if (sm_diag_log_record_once(log, app1, "ignored", "AXSubrole=AXUnknown")) {
            mask |= (1u << 1);
        }
        if (sm_diag_log_record_once(log, app2, "ignored", "AXSubrole=AXUnknown")) {
            mask |= (1u << 2);
        }
        bool all_fill = true;
        for (uint32_t i = 0u; i < SM_MAX_LOGGED_DIAGNOSTICS - 2u; i++) {
            SmAppId app = { .launched_at = 1u, .pid = 100 + (int32_t)i, .reserved = 0 };
            if (!sm_diag_log_record_once(log, app, "unavailable", "AXWindows: CannotComplete")) {
                all_fill = false;
            }
        }
        if (all_fill) {
            mask |= (1u << 3);
        }
        out_info[2] = (uint32_t)log->len;
        if (sm_diag_log_record_once(log, app1, "ignored", "AXSubrole=AXUnknown")) {
            mask |= (1u << 4);
        }
        out_info[3] = (uint32_t)log->len;
        SmAppId overflow = { .launched_at = 1u, .pid = 999, .reserved = 0 };
        if (sm_diag_log_record_once(log, overflow, "unavailable", "AXWindows: CannotComplete")) {
            mask |= (1u << 5);
        }
        out_info[4] = (uint32_t)log->len;
        out_info[0] = (uint32_t)SM_MAX_LOGGED_DIAGNOSTICS;
        out_info[1] = mask;
        sm_diag_log_clear(log);
        free(log);
        return SM_OK;
    }

    if (mode == 2u) {
        AXUIElementRef element = AXUIElementCreateSystemWide();
        SmWindowAttrs attrs = {
            .element = element,
            .mode = SM_ATTRS_FAILED,
            .batch = NULL,
            .failed_err = kAXErrorCannotComplete,
        };
        AXError pos_err = kAXErrorSuccess;
        bool pos_ok = sm_attrs_is_settable(&attrs, CFSTR("AXPosition"), &pos_err);
        AXError size_err = kAXErrorSuccess;
        bool size_ok = sm_attrs_is_settable(&attrs, CFSTR("AXSize"), &size_err);
        if (element != NULL) {
            CFRelease(element);
        }
        uint32_t mask = 0u;
        if (!pos_ok && pos_err == kAXErrorCannotComplete) {
            mask |= (1u << 0);
        }
        if (!size_ok && size_err == kAXErrorCannotComplete) {
            mask |= (1u << 1);
        }
        out_info[0] = mask;
        return SM_OK;
    }

    if (mode == 3u) {
        uint32_t mask = 0u;
        SmSensitiveStr title;
        sm_sstr_init(&title);
        if (sm_interpret_ax_title(CFSTR("Work"), kAXErrorSuccess, &title) == SM_ATTEMPT_OK
            && title.present && title.len == 4u && title.data != NULL
            && memcmp(title.data, "Work", 4u) == 0) {
            mask |= (1u << 0);
        }
        sm_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorNoValue, &title) == SM_ATTEMPT_OK
            && !title.present) {
            mask |= (1u << 1);
        }
        sm_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorAttributeUnsupported, &title) == SM_ATTEMPT_OK
            && !title.present) {
            mask |= (1u << 2);
        }
        sm_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorCannotComplete, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 3);
        }
        sm_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorAPIDisabled, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 4);
        }
        sm_sstr_free(&title);
        if (sm_interpret_ax_title(kCFBooleanTrue, kAXErrorSuccess, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 5);
        }
        sm_sstr_free(&title);
        out_info[0] = mask;
        return SM_OK;
    }

    return SM_ERR_INVALID;
}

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

SM_TEST_HOOK int32_t spaceman_mac_test_missing_window_id(void) {
    /* InvalidUIElement is always skipped. */
    if (!sm_should_skip_missing_window_id(
            kAXErrorInvalidUIElement,
            kAXErrorFailure, NULL,
            kAXErrorFailure, NULL,
            kAXErrorSuccess, false)) {
        return 1;
    }
    /* Non-transient missing AXRole or AXSubrole is skipped. */
    static const AXError kMissing[3] = {
        kAXErrorNoValue,
        kAXErrorAttributeUnsupported,
        kAXErrorInvalidUIElement,
    };
    for (size_t i = 0; i < 3u; i++) {
        if (!sm_should_skip_missing_window_id(
                kAXErrorFailure,
                kMissing[i], NULL,
                kAXErrorFailure, NULL,
                kAXErrorSuccess, false)) {
            return 2 + (int32_t)i;
        }
        if (!sm_should_skip_missing_window_id(
                kAXErrorFailure,
                kAXErrorSuccess, "AXWindow",
                kMissing[i], NULL,
                kAXErrorSuccess, false)) {
            return 5 + (int32_t)i;
        }
    }
    /* Non-window role and non-standard/empty subroles are skipped even on Failure. */
    if (!sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXScrollArea",
            kAXErrorFailure, NULL,
            kAXErrorSuccess, false)) {
        return 8;
    }
    if (!sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXWindow",
            kAXErrorSuccess, "AXDesktop",
            kAXErrorSuccess, false)) {
        return 9;
    }
    if (!sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXWindow",
            kAXErrorSuccess, "",
            kAXErrorSuccess, false)) {
        return 10;
    }
    /* Minimized AXStandardWindow without a CGWindowID is skipped. */
    if (!sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXWindow",
            kAXErrorSuccess, "AXStandardWindow",
            kAXErrorSuccess, true)) {
        return 11;
    }
    /* Non-minimized or unreadable AXStandardWindow stays Unavailable. */
    if (sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXWindow",
            kAXErrorSuccess, "AXStandardWindow",
            kAXErrorSuccess, false)) {
        return 12;
    }
    if (sm_should_skip_missing_window_id(
            kAXErrorFailure,
            kAXErrorSuccess, "AXWindow",
            kAXErrorSuccess, "AXStandardWindow",
            kAXErrorCannotComplete, false)) {
        return 13;
    }
    /* Transient _AXUIElementGetWindow or role/subrole errors stay Unavailable. */
    static const AXError kTransient[2] = { kAXErrorCannotComplete, kAXErrorAPIDisabled };
    for (size_t i = 0; i < 2u; i++) {
        if (sm_should_skip_missing_window_id(
                kTransient[i],
                kAXErrorSuccess, "AXScrollArea",
                kAXErrorSuccess, "AXDesktop",
                kAXErrorSuccess, true)) {
            return 14 + (int32_t)i;
        }
        if (sm_should_skip_missing_window_id(
                kAXErrorNoValue,
                kTransient[i], NULL,
                kAXErrorSuccess, "AXDesktop",
                kAXErrorSuccess, false)) {
            return 16 + (int32_t)i;
        }
        if (sm_should_skip_missing_window_id(
                kAXErrorNoValue,
                kAXErrorSuccess, "AXWindow",
                kTransient[i], NULL,
                kAXErrorSuccess, false)) {
            return 18 + (int32_t)i;
        }
    }
    if (sm_should_skip_missing_window_id(
            kAXErrorNoValue,
            kAXErrorSuccess, "AXWindow",
            kAXErrorFailure, NULL,
            kAXErrorSuccess, false)) {
        return 20;
    }
    if (sm_should_skip_missing_window_id(
            kAXErrorNoValue,
            kAXErrorFailure, NULL,
            kAXErrorFailure, NULL,
            kAXErrorSuccess, false)) {
        return 21;
    }
    return 0;
}
