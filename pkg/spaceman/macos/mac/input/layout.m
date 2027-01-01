/* TIS keyboard layout snapshot, FNV-1a, and `UCKeyTranslate` wrapper (main thread only).
 *
 * Ports oracle `src/keyboard_layout.rs`. See `input.m` for module-wide privacy invariants.
 */
#include "input/input_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 2. TIS keyboard layout snapshot (main thread only)                        */
/* ========================================================================= */

typedef struct SmKeyOutput {
    uint16_t key_code;
    uint8_t flags;
    uint32_t scalar;
} SmKeyOutput;

static bool sm_buf_put_cfstring(SmBuf *b, CFTypeRef value) {
    if (value == NULL || CFGetTypeID(value) != CFStringGetTypeID()) {
        return false;
    }
    CFStringRef str = (CFStringRef)value;
    CFIndex utf16_len = CFStringGetLength(str);
    if (utf16_len < 0) {
        return false;
    }
    if (utf16_len == 0) {
        sm_buf_put_u32(b, 0);
        return !b->oom;
    }
    CFRange range = CFRangeMake(0, utf16_len);
    CFIndex used = 0;
    CFIndex converted = CFStringGetBytes(
        str, range, kCFStringEncodingUTF8, 0, false, NULL, 0, &used
    );
    if (converted != utf16_len || used < 0 || (uint64_t)used > (uint64_t)UINT32_MAX) {
        return false;
    }
    if (!sm_buf_reserve(b, 4u + (size_t)used)) {
        return false;
    }
    sm_buf_put_u32(b, (uint32_t)used);
    if (used > 0) {
        CFIndex written = 0;
        CFIndex conv2 = CFStringGetBytes(
            str, range, kCFStringEncodingUTF8, 0, false, b->data + b->len, used, &written
        );
        if (conv2 != utf16_len || written != used) {
            return false;
        }
        b->len += (size_t)written;
    }
    return !b->oom;
}

/* Returns: 1 = has valid data, 0 = property absent (e.g. IME), -1 = malformed/empty data. */
int sm_tis_layout_data(
    void *source,
    const uint8_t **out_bytes,
    size_t *out_len
) {
    *out_bytes = NULL;
    *out_len = 0;
    if (source == NULL) {
        return 0;
    }
    CFTypeRef raw = TISGetInputSourceProperty(
        (TISInputSourceRef)source, kTISPropertyUnicodeKeyLayoutData
    );
    if (raw == NULL) {
        return 0;
    }
    if (CFGetTypeID(raw) != CFDataGetTypeID()) {
        return -1;
    }
    CFDataRef data = (CFDataRef)raw;
    CFIndex length = CFDataGetLength(data);
    const UInt8 *ptr = CFDataGetBytePtr(data);
    if (length <= 0 || ptr == NULL) {
        return -1;
    }
    *out_bytes = (const uint8_t *)ptr;
    *out_len = (size_t)length;
    return 1;
}

uint64_t sm_fnv1a_64(uint64_t seed, const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0u) {
        return seed;
    }
    uint64_t hash = seed;
    for (size_t i = 0; i < len; i++) {
        hash ^= (uint64_t)bytes[i];
        hash *= SM_FNV1A_PRIME;
    }
    return hash;
}

static bool sm_tis_layout_hash(TISInputSourceRef source, uint64_t *out_hash) {
    const uint8_t *bytes = NULL;
    size_t len = 0;
    int rc = sm_tis_layout_data(source, &bytes, &len);
    if (rc < 0) {
        return false;
    }
    *out_hash = (rc == 0) ? 0ull : sm_fnv1a_64(SM_FNV1A_OFFSET, bytes, len);
    return true;
}

static bool sm_utf16_one_scalar(
    const UniChar *utf16,
    size_t len,
    bool *out_has_scalar,
    uint32_t *out_scalar
) {
    *out_has_scalar = false;
    *out_scalar = 0;
    size_t scalars = 0;
    uint32_t first = 0;
    size_t i = 0;
    while (i < len) {
        uint16_t u0 = (uint16_t)utf16[i];
        uint32_t scalar = 0;
        if (u0 >= 0xD800u && u0 <= 0xDBFFu) {
            if (i + 1 >= len) {
                return false;
            }
            uint16_t u1 = (uint16_t)utf16[i + 1];
            if (u1 < 0xDC00u || u1 > 0xDFFFu) {
                return false;
            }
            scalar = 0x10000u + (((uint32_t)u0 - 0xD800u) << 10) + ((uint32_t)u1 - 0xDC00u);
            i += 2;
        } else if (u0 >= 0xDC00u && u0 <= 0xDFFFu) {
            return false;
        } else {
            scalar = (uint32_t)u0;
            i += 1;
        }
        if (scalars == 0) {
            first = scalar;
        }
        scalars += 1;
    }
    if (scalars == 1) {
        *out_has_scalar = true;
        *out_scalar = first;
    }
    return true;
}

bool sm_uc_translate_raw(
    const void *layout,
    uint16_t key_code,
    uint32_t modifier_state,
    uint32_t keyboard_type,
    uint32_t options,
    bool *out_has_scalar,
    uint32_t *out_scalar,
    uint32_t *out_dead_state
) {
    UInt32 dead_state = 0;
    UniCharCount actual_len = 0;
    UniChar utf16[16];
    memset(utf16, 0, sizeof(utf16));
    OSStatus status = UCKeyTranslate(
        (const UCKeyboardLayout *)layout,
        (UInt16)key_code,
        (UInt16)kUCKeyActionDown,
        (UInt32)modifier_state,
        (UInt32)keyboard_type,
        (OptionBits)options,
        &dead_state,
        (UniCharCount)(sizeof(utf16) / sizeof(utf16[0])),
        &actual_len,
        utf16
    );
    if (status != noErr || actual_len > (UniCharCount)(sizeof(utf16) / sizeof(utf16[0]))) {
        return false;
    }
    *out_dead_state = (uint32_t)dead_state;
    if (actual_len == 0) {
        *out_has_scalar = false;
        *out_scalar = 0;
        return true;
    }
    return sm_utf16_one_scalar(utf16, (size_t)actual_len, out_has_scalar, out_scalar);
}

__attribute__((visibility("hidden")))
bool sm_scan_layout_keys(
    SmKeyTranslateFn translate,
    const void *translate_ctx,
    uint32_t held_state,
    uint32_t keyboard_type,
    SmLayoutKeyVisitorFn visit,
    void *visitor_ctx
) {
    if (translate == NULL || visit == NULL) {
        return false;
    }
    for (uint16_t key_code = 0u; key_code < SM_VIRTUAL_KEY_COUNT; key_code++) {
        for (uint32_t s = 0u; s < 2u; s++) {
            bool shift = (s == 1u);
            uint32_t state = held_state | (shift ? SM_UC_SHIFT_STATE : 0u);
            bool has_scalar = false;
            uint32_t scalar = 0u;
            uint32_t ignored_dead = 0u;
            if (!translate(
                    translate_ctx, key_code, state, keyboard_type,
                    (uint32_t)kUCKeyTranslateNoDeadKeysMask,
                    &has_scalar, &scalar, &ignored_dead
                )) {
                return false;
            }
            if (!has_scalar) {
                continue;
            }
            bool ignored_has = false;
            uint32_t ignored_scalar = 0u;
            uint32_t dead_state = 0u;
            if (!translate(
                    translate_ctx, key_code, state, keyboard_type,
                    0u,
                    &ignored_has, &ignored_scalar, &dead_state
                )) {
                return false;
            }
            visit(visitor_ctx, key_code, shift, dead_state != 0u, scalar);
        }
    }
    return true;
}

typedef struct SmKeyTableSink {
    SmKeyOutput *entries;
    uint16_t count;
} SmKeyTableSink;

static void sm_collect_key_table_entry(
    void *visitor_ctx,
    uint16_t key_code,
    bool shift,
    bool dead,
    uint32_t scalar
) {
    SmKeyTableSink *sink = (SmKeyTableSink *)visitor_ctx;
    uint8_t flags = 0u;
    if (shift) {
        flags |= SM_KEY_FLAG_SHIFT;
    }
    if (dead) {
        flags |= SM_KEY_FLAG_DEAD;
    }
    sink->entries[sink->count++] = (SmKeyOutput){
        .key_code = key_code,
        .flags = flags,
        .scalar = scalar,
    };
}

static bool sm_write_key_table_with(
    SmBuf *b,
    SmKeyTranslateFn translate,
    const void *context,
    uint32_t held_state,
    uint32_t keyboard_type
) {
    SmKeyOutput entries[SM_VIRTUAL_KEY_COUNT * 2u];
    SmKeyTableSink sink = { .entries = entries, .count = 0u };
    if (!sm_scan_layout_keys(
            translate, context, held_state, keyboard_type,
            sm_collect_key_table_entry, &sink
        )) {
        return false;
    }

    sm_buf_put_u16(b, sink.count);
    for (uint16_t i = 0; i < sink.count; i++) {
        sm_buf_put_u16(b, entries[i].key_code);
        sm_buf_put_u8(b, entries[i].flags);
        sm_buf_put_u32(b, entries[i].scalar);
    }
    return !b->oom;
}

static bool sm_write_key_table(
    SmBuf *b,
    const uint8_t *layout_bytes,
    UInt32 held_state,
    UInt32 keyboard_type
) {
    return sm_write_key_table_with(
        b, sm_uc_translate_raw, layout_bytes, (uint32_t)held_state, (uint32_t)keyboard_type
    );
}

int32_t spaceman_mac_keyboard_layout(
    uint8_t fingerprint_only,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;

    TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
    TISInputSourceRef layout = TISCopyCurrentKeyboardLayoutInputSource();
    TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    int32_t result = SM_ERR_UNAVAILABLE;

    if (selected == NULL || layout == NULL || ascii == NULL) {
        goto cleanup;
    }

    uint64_t selected_hash = 0;
    uint64_t primary_hash = 0;
    uint64_t ascii_hash = 0;
    if (!sm_tis_layout_hash(selected, &selected_hash)) {
        result = SM_ERR_FAILED;
        goto cleanup;
    }
    if (selected_hash != 0) {
        primary_hash = selected_hash;
    } else if (!sm_tis_layout_hash(layout, &primary_hash)) {
        result = SM_ERR_FAILED;
        goto cleanup;
    }
    if (!sm_tis_layout_hash(ascii, &ascii_hash)) {
        result = SM_ERR_FAILED;
        goto cleanup;
    }

    SmBuf *b = sm_pending_begin(false);
    if (b == NULL) {
        result = SM_ERR_FAILED;
        goto cleanup;
    }
    sm_buf_put_header(b, (uint16_t)SM_WIRE_KEYBOARD_LAYOUT);

    CFTypeRef selected_id = TISGetInputSourceProperty(selected, kTISPropertyInputSourceID);
    CFTypeRef layout_id = TISGetInputSourceProperty(layout, kTISPropertyInputSourceID);
    CFTypeRef ascii_id = TISGetInputSourceProperty(ascii, kTISPropertyInputSourceID);
    if (!sm_buf_put_cfstring(b, selected_id)
        || !sm_buf_put_cfstring(b, layout_id)
        || !sm_buf_put_cfstring(b, ascii_id)) {
        sm_buf_reset(b, false);
        result = SM_ERR_FAILED;
        goto cleanup;
    }

    sm_buf_put_u64(b, primary_hash);
    sm_buf_put_u64(b, ascii_hash);
    sm_buf_put_u8(b, fingerprint_only != 0 ? 1u : 0u);

    if (fingerprint_only == 0) {
        const uint8_t *typing_bytes = NULL;
        size_t typing_len = 0;
        int typing_rc = sm_tis_layout_data(selected, &typing_bytes, &typing_len);
        if (typing_rc == 0) {
            typing_rc = sm_tis_layout_data(layout, &typing_bytes, &typing_len);
        }
        const uint8_t *ascii_bytes = NULL;
        size_t ascii_len = 0;
        int ascii_rc = sm_tis_layout_data(ascii, &ascii_bytes, &ascii_len);
        if (typing_rc <= 0 || ascii_rc <= 0) {
            sm_buf_reset(b, false);
            result = SM_ERR_UNAVAILABLE;
            goto cleanup;
        }
        UInt32 keyboard_type = (UInt32)LMGetKbdType();
        /* Table order matches `observe_decode_keyboard_layout`: primary, option, ascii_fallback. */
        if (!sm_write_key_table(b, typing_bytes, 0u, keyboard_type)
            || !sm_write_key_table(b, typing_bytes, SM_UC_OPTION_STATE, keyboard_type)
            || !sm_write_key_table(b, ascii_bytes, 0u, keyboard_type)) {
            sm_buf_reset(b, false);
            result = SM_ERR_FAILED;
            goto cleanup;
        }
    }

    result = sm_pending_finish(b, out, out_cap, out_len);

cleanup:
    if (selected != NULL) {
        CFRelease(selected);
    }
    if (layout != NULL) {
        CFRelease(layout);
    }
    if (ascii != NULL) {
        CFRelease(ascii);
    }
    return result;
}

typedef struct SmTestKeyEntry {
    uint16_t key_code;
    uint32_t modifier_state;
    uint8_t flags;
    uint32_t dead_state;
    uint8_t utf16_len;
    UniChar utf16[16];
} SmTestKeyEntry;

typedef struct SmTestKeyTable {
    const SmTestKeyEntry *entries;
    size_t count;
} SmTestKeyTable;

static bool sm_test_translate_key(
    const void *context,
    uint16_t key_code,
    uint32_t modifier_state,
    uint32_t keyboard_type,
    uint32_t options,
    bool *out_has_scalar,
    uint32_t *out_scalar,
    uint32_t *out_dead_state
) {
    (void)keyboard_type;
    const SmTestKeyTable *table = (const SmTestKeyTable *)context;
    *out_has_scalar = false;
    *out_scalar = 0u;
    *out_dead_state = 0u;
    for (size_t i = 0u; i < table->count; i++) {
        const SmTestKeyEntry *e = &table->entries[i];
        if (e->key_code != key_code || e->modifier_state != modifier_state) {
            continue;
        }
        bool no_dead = (options & (uint32_t)kUCKeyTranslateNoDeadKeysMask) != 0u;
        if (no_dead) {
            if ((e->flags & 1u) != 0u) {
                return false;
            }
            if (e->utf16_len == 0u) {
                return true;
            }
            return sm_utf16_one_scalar(e->utf16, (size_t)e->utf16_len, out_has_scalar, out_scalar);
        }
        if ((e->flags & 2u) != 0u) {
            return false;
        }
        *out_dead_state = e->dead_state;
        return true;
    }
    return true;
}

SM_TEST_HOOK int32_t spaceman_mac_test_write_key_table(
    const uint8_t *payload,
    uint64_t payload_len,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_len
) {
    if (out_len == NULL || (payload_len > 0u && payload == NULL)) {
        return SM_ERR_INVALID;
    }
    *out_len = 0u;
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);
    uint32_t held_state = 0u;
    uint32_t entry_count = 0u;
    if (!sm_read_u32(&r, &held_state)
        || !sm_read_u32(&r, &entry_count)
        || entry_count > 1024u
        || entry_count > sm_reader_remaining(&r) / 12u) {
        return SM_ERR_INVALID;
    }
    SmTestKeyEntry *entries = NULL;
    if (entry_count > 0u) {
        entries = (SmTestKeyEntry *)calloc((size_t)entry_count, sizeof(SmTestKeyEntry));
        if (entries == NULL) {
            return SM_ERR_FAILED;
        }
    }
    for (uint32_t i = 0u; i < entry_count; i++) {
        SmTestKeyEntry *e = &entries[i];
        if (!sm_read_u16(&r, &e->key_code)
            || e->key_code >= SM_VIRTUAL_KEY_COUNT
            || !sm_read_u32(&r, &e->modifier_state)
            || !sm_read_u8(&r, &e->flags)
            || (e->flags & (uint8_t)~0x03u) != 0u
            || !sm_read_u32(&r, &e->dead_state)
            || !sm_read_u8(&r, &e->utf16_len)
            || e->utf16_len > 16u) {
            free(entries);
            return SM_ERR_INVALID;
        }
        for (uint8_t j = 0u; j < e->utf16_len; j++) {
            uint16_t unit = 0u;
            if (!sm_read_u16(&r, &unit)) {
                free(entries);
                return SM_ERR_INVALID;
            }
            e->utf16[j] = (UniChar)unit;
        }
    }
    if (sm_reader_remaining(&r) != 0u) {
        free(entries);
        return SM_ERR_INVALID;
    }

    SmTestKeyTable table = { .entries = entries, .count = (size_t)entry_count };
    SmBuf buf;
    sm_buf_init(&buf, false);
    bool ok = sm_write_key_table_with(&buf, sm_test_translate_key, &table, held_state, 0u);
    free(entries);
    if (!ok) {
        sm_buf_free(&buf);
        return SM_ERR_FAILED;
    }
    *out_len = (uint64_t)buf.len;
    if ((uint64_t)buf.len > out_cap) {
        sm_buf_free(&buf);
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (buf.len > 0u) {
        if (out == NULL) {
            sm_buf_free(&buf);
            return SM_ERR_INVALID;
        }
        if (buf.data == NULL) {
            sm_buf_free(&buf);
            return SM_ERR_FAILED;
        }
        memcpy(out, buf.data, buf.len);
    }
    sm_buf_free(&buf);
    return SM_OK;
}
