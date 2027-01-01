/* Sensitive UTF-8 string helpers, once-per-incarnation title-free diagnostics,
 * 16-attribute batched AX reader, missing-window-ID checks, and sensitive
 * window rule probe (`pkg/spaceman/macos/mac/observe/attrs.m`).
 *
 * Privacy invariant: `AXTitle` and `AXDocument` stay strictly in memory, are
 * wiped with `sm_mem_wipe` / `sm_buf_wipe` after use, and are NEVER logged.
 */

#include "observe/observe_shared.h"
#include "spaceman_mac_test.h"

/* Matches oracle `window_memory::MAX_DOCUMENT_LEN`. */
#define SM_MAX_DOCUMENT_CHARS 1024u

/* ------------------------------------------------------------------------- */
/* Small numeric, geometry, UTF-8, and sensitive-string helpers              */
/* ------------------------------------------------------------------------- */

__attribute__((visibility("hidden")))
void sm_obs_sstr_init(SmSensitiveStr *s) {
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
    s->present = false;
}

__attribute__((visibility("hidden")))
void sm_obs_sstr_free(SmSensitiveStr *s) {
    if (s->data != NULL && s->cap > 0) {
        sm_mem_wipe(s->data, s->cap);
    }
    free(s->data);
    s->data = NULL;
    s->len = 0;
    s->cap = 0;
    s->present = false;
}

__attribute__((visibility("hidden")))
bool sm_obs_cfstr_to_sstr(CFStringRef str, SmSensitiveStr *out) {
    sm_obs_sstr_free(out);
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

__attribute__((visibility("hidden")))
void sm_obs_utf8_trim_start(const uint8_t **ptr, size_t *len) {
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
__attribute__((visibility("hidden")))
void sm_obs_normalize_document_inplace(SmSensitiveStr *s) {
    if (!s->present || s->len == 0 || s->data == NULL) {
        sm_obs_sstr_free(s);
        return;
    }
    const uint8_t *p = (const uint8_t *)s->data;
    size_t n = s->len;
    sm_obs_utf8_trim_start(&p, &n);
    n = sm_utf8_trim_end_len(p, n);
    if (n == 0) {
        sm_obs_sstr_free(s);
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
        sm_obs_sstr_free(s);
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

__attribute__((visibility("hidden")))
void sm_obs_sanitize_ax_token(const char *raw, char *out, size_t out_cap) {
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

__attribute__((visibility("hidden")))
void sm_obs_log_once(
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
/* 16-attribute batched reader (`window_attributes.rs`)                      */
/* ------------------------------------------------------------------------- */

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

__attribute__((visibility("hidden")))
void sm_obs_attrs_read(SmWindowAttrs *attrs, AXUIElementRef element) {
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

__attribute__((visibility("hidden")))
void sm_obs_attrs_free(SmWindowAttrs *attrs) {
    if (attrs->batch != NULL) {
        CFRelease(attrs->batch);
        attrs->batch = NULL;
    }
}

/* Returns a +1 retained `CFTypeRef` matching `expected_type`, or NULL with `*out_err` set. */
__attribute__((visibility("hidden")))
CFTypeRef sm_obs_attrs_copy_typed(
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

__attribute__((visibility("hidden")))
bool sm_obs_attrs_optional_bool(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    bool *out_val,
    AXError *out_err
) {
    *out_val = false;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_obs_attrs_copy_typed(attrs, which, CFBooleanGetTypeID(), &err);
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

__attribute__((visibility("hidden")))
bool sm_obs_attrs_is_settable(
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
__attribute__((visibility("hidden")))
bool sm_obs_attrs_frame_result(
    const SmWindowAttrs *attrs,
    bool *out_has_frame,
    SmRect *out_frame,
    AXError *out_err
) {
    *out_has_frame = false;
    AXError err = kAXErrorSuccess;
    CFTypeRef pos_raw = sm_obs_attrs_copy_typed(attrs, SM_ATTR_POSITION, AXValueGetTypeID(), &err);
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

    CFTypeRef size_raw = sm_obs_attrs_copy_typed(attrs, SM_ATTR_SIZE, AXValueGetTypeID(), &err);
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

__attribute__((visibility("hidden")))
bool sm_obs_attrs_optional_typed(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    CFTypeID expected_type,
    CFTypeRef *out_val,
    AXError *out_transient
) {
    *out_val = NULL;
    *out_transient = kAXErrorSuccess;
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_obs_attrs_copy_typed(attrs, which, expected_type, &err);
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

__attribute__((visibility("hidden")))
bool sm_obs_present_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
) {
    CFTypeRef raw = NULL;
    if (!sm_obs_attrs_optional_typed(attrs, which, AXUIElementGetTypeID(), &raw, out_transient)) {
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

__attribute__((visibility("hidden")))
bool sm_obs_title_button_result(
    const SmWindowAttrs *attrs,
    SmWinAttr which,
    SmTitleButton *out_btn,
    AXError *out_transient
) {
    CFTypeRef raw = NULL;
    if (!sm_obs_attrs_optional_typed(attrs, which, AXUIElementGetTypeID(), &raw, out_transient)) {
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

__attribute__((visibility("hidden")))
bool sm_obs_element_button_result(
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

__attribute__((visibility("hidden")))
SmTitleButton sm_obs_present_button(const SmWindowAttrs *attrs, SmWinAttr which) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_obs_attrs_copy_typed(attrs, which, AXUIElementGetTypeID(), &err);
    if (raw == NULL) {
        return SM_BTN_ABSENT;
    }
    CFRelease(raw);
    return SM_BTN_ENABLED;
}

__attribute__((visibility("hidden")))
SmTitleButton sm_obs_title_button(const SmWindowAttrs *attrs, SmWinAttr which) {
    AXError err = kAXErrorSuccess;
    CFTypeRef raw = sm_obs_attrs_copy_typed(attrs, which, AXUIElementGetTypeID(), &err);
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

__attribute__((visibility("hidden")))
bool sm_obs_loggable_ignored_frame(const SmWindowAttrs *attrs, SmRect output) {
    bool minimized = false;
    bool fullscreen = false;
    AXError err = kAXErrorSuccess;
    if ((sm_obs_attrs_optional_bool(attrs, SM_ATTR_MINIMIZED, &minimized, &err) && minimized)
        || (sm_obs_attrs_optional_bool(attrs, SM_ATTR_FULLSCREEN, &fullscreen, &err) && fullscreen)) {
        return false;
    }
    bool has_frame = false;
    SmRect frame = { 0, 0, 0, 0 };
    if (!sm_obs_attrs_frame_result(attrs, &has_frame, &frame, &err) || !has_frame) {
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
        sm_obs_sanitize_ax_token(value, out, out_cap);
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
    bool ok = sm_obs_cfstr_to_sstr((CFStringRef)raw, out);
    CFRelease(raw);
    return ok ? kAXErrorSuccess : kAXErrorFailure;
}

/* Returns true when an element lacking a `CGWindowID` may be skipped, or false after writing a
 * title-free diagnostic string (using `status=` rather than `error=` for Recovery.swift) into
 * `reason` when the app must stay `Unavailable` (#998). */
__attribute__((visibility("hidden")))
bool sm_obs_check_missing_window_id(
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
    sm_obs_sstr_init(&role_s);
    sm_obs_sstr_init(&sub_s);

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
    sm_obs_sstr_free(&sub_s);
    sm_obs_sstr_free(&role_s);
    return skip;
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
    return sm_obs_cfstr_to_sstr((CFStringRef)raw, out_title) ? SM_ATTEMPT_OK : SM_ATTEMPT_UNAVAILABLE;
}

static int32_t sm_probe_title_attempt(AXUIElementRef window, void *context) {
    SmSensitiveStr *out_title = (SmSensitiveStr *)context;
    sm_obs_sstr_free(out_title);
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
        sm_obs_sstr_init(&title);
        int32_t status = sm_with_managed_window_attempt(*window, sm_probe_title_attempt, &title, NULL);
        bool resolved = (status == SM_OK);

        SmBuf *buf = sm_pending_begin(true);
        if (buf == NULL) {
            sm_obs_sstr_free(&title);
            return SM_ERR_FAILED;
        }
        sm_buf_put_header(buf, SM_WIRE_WINDOW_RULE_PROBE);
        sm_buf_put_cstr(buf, bundle_id);
        sm_buf_put_u8(buf, resolved ? 1u : 0u);
        sm_buf_put_opt_str(buf, title.data, title.len, resolved && title.present);
        sm_obs_sstr_free(&title);
        return sm_pending_finish(buf, out, out_cap, out_len);
    }
}

/* ------------------------------------------------------------------------- */
/* Pure parity test hooks (`observe/attrs.m`)                                */
/* ------------------------------------------------------------------------- */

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
        sm_obs_sanitize_ax_token(raw, safe, sizeof(safe));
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
        bool pos_ok = sm_obs_attrs_is_settable(&attrs, CFSTR("AXPosition"), &pos_err);
        AXError size_err = kAXErrorSuccess;
        bool size_ok = sm_obs_attrs_is_settable(&attrs, CFSTR("AXSize"), &size_err);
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
        sm_obs_sstr_init(&title);
        if (sm_interpret_ax_title(CFSTR("Work"), kAXErrorSuccess, &title) == SM_ATTEMPT_OK
            && title.present && title.len == 4u && title.data != NULL
            && memcmp(title.data, "Work", 4u) == 0) {
            mask |= (1u << 0);
        }
        sm_obs_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorNoValue, &title) == SM_ATTEMPT_OK
            && !title.present) {
            mask |= (1u << 1);
        }
        sm_obs_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorAttributeUnsupported, &title) == SM_ATTEMPT_OK
            && !title.present) {
            mask |= (1u << 2);
        }
        sm_obs_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorCannotComplete, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 3);
        }
        sm_obs_sstr_free(&title);
        if (sm_interpret_ax_title(NULL, kAXErrorAPIDisabled, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 4);
        }
        sm_obs_sstr_free(&title);
        if (sm_interpret_ax_title(kCFBooleanTrue, kAXErrorSuccess, &title) == SM_ATTEMPT_UNAVAILABLE
            && !title.present) {
            mask |= (1u << 5);
        }
        sm_obs_sstr_free(&title);
        out_info[0] = mask;
        return SM_OK;
    }

    return SM_ERR_INVALID;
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
