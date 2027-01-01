/* Private shared declarations for `observe.m` and `observe/`.
 *
 * All promoted cross-file helpers carry the `sm_obs_` prefix and hidden
 * visibility so they are never exported from the binary.
 */
#pragma once

#include "internal.h"

#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Matches oracle `layout_tree::MIN_TILE_EXTENT` (#702). */
#define SM_MIN_MANAGEABLE_DIM 50
/* Matches oracle `observe.rs` diagnostic deduplication limits. */
#define SM_MAX_LOGGED_DIAGNOSTICS 256u
#define SM_MAX_AX_TOKEN_CHARS     64u

/* ------------------------------------------------------------------------- */
/* Shared types                                                              */
/* ------------------------------------------------------------------------- */

typedef struct SmSensitiveStr {
    char *data;
    size_t len;
    size_t cap;
    bool present;
} SmSensitiveStr;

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

/* ------------------------------------------------------------------------- */
/* `observe/attrs.m`: sensitive strings, diagnostics, and batched AX attrs   */
/* ------------------------------------------------------------------------- */

__attribute__((visibility("hidden")))
extern void sm_obs_sstr_init(SmSensitiveStr *s);
__attribute__((visibility("hidden")))
extern void sm_obs_sstr_free(SmSensitiveStr *s);
__attribute__((visibility("hidden")))
extern bool sm_obs_cfstr_to_sstr(CFStringRef str, SmSensitiveStr *out);
__attribute__((visibility("hidden")))
extern void sm_obs_utf8_trim_start(const uint8_t **ptr, size_t *len);
__attribute__((visibility("hidden")))
extern void sm_obs_normalize_document_inplace(SmSensitiveStr *s);
__attribute__((visibility("hidden")))
extern void sm_obs_sanitize_ax_token(const char *raw, char *out, size_t out_cap);
__attribute__((visibility("hidden")))
extern void sm_obs_log_once(
    SmAppId app,
    const char *bundle_id,
    const char *kind,
    const char *detail
);

__attribute__((visibility("hidden")))
extern void sm_obs_attrs_read(SmWindowAttrs *attrs, AXUIElementRef element);
__attribute__((visibility("hidden")))
extern void sm_obs_attrs_free(SmWindowAttrs *attrs);
__attribute__((visibility("hidden")))
extern CFTypeRef sm_obs_attrs_copy_typed(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    CFTypeID expected_type,
    AXError *out_err
);
__attribute__((visibility("hidden")))
extern bool sm_obs_attrs_optional_bool(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    bool *out_val,
    AXError *out_err
);
__attribute__((visibility("hidden")))
extern bool sm_obs_attrs_is_settable(
    const SmWindowAttrs *attrs,
    CFStringRef name,
    AXError *out_err
);
__attribute__((visibility("hidden")))
extern bool sm_obs_attrs_frame_result(
    const SmWindowAttrs *attrs,
    bool *out_has_frame,
    SmRect *out_frame,
    AXError *out_err
);
__attribute__((visibility("hidden")))
extern bool sm_obs_attrs_optional_typed(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    CFTypeID expected_type,
    CFTypeRef *out_val,
    AXError *out_transient
);
__attribute__((visibility("hidden")))
extern bool sm_obs_present_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
);
__attribute__((visibility("hidden")))
extern bool sm_obs_title_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
);
__attribute__((visibility("hidden")))
extern bool sm_obs_element_button_result(
    AXUIElementRef window,
    CFStringRef name,
    SmTitleButton *out_btn,
    AXError *out_transient
);
__attribute__((visibility("hidden")))
extern SmTitleButton sm_obs_present_button(const SmWindowAttrs *attrs, SmWinAttr which);
__attribute__((visibility("hidden")))
extern SmTitleButton sm_obs_title_button(const SmWindowAttrs *attrs, SmWinAttr which);
__attribute__((visibility("hidden")))
extern bool sm_obs_loggable_ignored_frame(const SmWindowAttrs *attrs, SmRect output);
__attribute__((visibility("hidden")))
extern bool sm_obs_check_missing_window_id(
    AXUIElementRef element,
    AXError wid_err,
    char *reason,
    size_t reason_cap
);

/* ------------------------------------------------------------------------- */
/* `observe/classify.m`: pure window classification                          */
/* ------------------------------------------------------------------------- */

__attribute__((visibility("hidden")))
extern bool sm_obs_parse_subrole_bytes(const uint8_t *s, size_t len, SmWindowSubrole *out);
__attribute__((visibility("hidden")))
extern const char *sm_obs_subrole_name(SmWindowSubrole subrole);
__attribute__((visibility("hidden")))
extern const char *sm_obs_button_name(SmTitleButton btn);
__attribute__((visibility("hidden")))
extern bool sm_obs_is_file_panel_identifier(const uint8_t *ident, size_t len);
__attribute__((visibility("hidden")))
extern bool sm_obs_is_chromium_popup(
    const uint8_t *bundle,
    size_t bundle_len,
    bool title_ui_element,
    bool has_doc,
    const uint8_t *doc,
    size_t doc_len
);
__attribute__((visibility("hidden")))
extern bool sm_obs_needs_zoom_button(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
);
__attribute__((visibility("hidden")))
extern bool sm_obs_is_ignored(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
);
__attribute__((visibility("hidden")))
extern bool sm_obs_is_dialog(
    bool accessory,
    SmWindowSubrole subrole,
    bool modal,
    SmTitleBar bar,
    SmDialogHint hint
);
__attribute__((visibility("hidden")))
extern bool sm_obs_is_rescuable_offscreen_dialog(SmOffscreenDialogTraits traits);
