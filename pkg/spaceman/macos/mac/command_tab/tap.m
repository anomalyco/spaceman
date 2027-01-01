/* Scoped HID `CGEventTap`, layout-aware switcher letter resolution, and their
 * hidden test hooks.
 */
#include "command_tab/command_tab_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 6. Scoped HID `CGEventTap` and layout-aware letter resolution             */
/* ========================================================================= */

static SmCtLetterKeys sm_ct_letters_empty(void) {
    SmCtLetterKeys keys = {
        .grave = SM_CT_KEY_NONE,
        .this_desk = SM_CT_KEY_NONE,
        .float_key = SM_CT_KEY_NONE,
        .left = SM_CT_KEY_NONE,
        .down = SM_CT_KEY_NONE,
        .up = SM_CT_KEY_NONE,
        .right = SM_CT_KEY_NONE,
        .bring = SM_CT_KEY_NONE,
        .quit = SM_CT_KEY_NONE,
    };
    return keys;
}

static bool sm_ct_is_keypad_key(uint16_t key_code) {
    switch (key_code) {
        case 0x41: case 0x43: case 0x45: case 0x47: case 0x4b:
        case 0x4c: case 0x4e: case 0x51: case 0x52: case 0x53:
        case 0x54: case 0x55: case 0x56: case 0x57: case 0x58:
        case 0x59: case 0x5b: case 0x5c: case 0x5f:
            return true;
        default:
            return false;
    }
}

typedef struct SmCtKeyOutput {
    uint16_t key_code;
    bool shift;
    bool dead;
    uint32_t scalar;
} SmCtKeyOutput;

static bool sm_ct_hash_source_id(TISInputSourceRef source, uint64_t *io_hash) {
    CFTypeRef raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    if (raw == NULL || CFGetTypeID(raw) != CFStringGetTypeID()) {
        return false;
    }
    CFStringRef str = (CFStringRef)raw;
    char buf[256];
    if (CFStringGetCString(str, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        *io_hash = sm_fnv1a_64(*io_hash, (const uint8_t *)buf, strlen(buf));
        uint8_t sep = 0u;
        *io_hash = sm_fnv1a_64(*io_hash, &sep, 1u);
        return true;
    }
    CFIndex len = CFStringGetLength(str);
    CFIndex max_size = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    if (max_size <= 0) {
        return false;
    }
    char *heap = (char *)malloc((size_t)max_size);
    if (heap == NULL) {
        return false;
    }
    bool ok = CFStringGetCString(str, heap, max_size, kCFStringEncodingUTF8);
    if (ok) {
        *io_hash = sm_fnv1a_64(*io_hash, (const uint8_t *)heap, strlen(heap));
        uint8_t sep = 0u;
        *io_hash = sm_fnv1a_64(*io_hash, &sep, 1u);
    }
    free(heap);
    return ok;
}

static bool sm_ct_collect_outputs(
    const uint8_t *layout_bytes,
    UInt32 keyboard_type,
    SmCtKeyOutput *out,
    size_t *out_count
) {
    size_t count = 0u;
    for (uint16_t key_code = 0u; key_code < SM_VIRTUAL_KEY_COUNT; key_code++) {
        for (uint32_t s = 0u; s < 2u; s++) {
            bool shift = (s == 1u);
            uint32_t state = shift ? SM_UC_SHIFT_STATE : 0u;
            bool has_scalar = false;
            uint32_t scalar = 0u;
            uint32_t ignored_dead = 0u;
            if (!sm_uc_translate_raw(
                    layout_bytes, key_code, state, (uint32_t)keyboard_type,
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
            if (!sm_uc_translate_raw(
                    layout_bytes, key_code, state, (uint32_t)keyboard_type,
                    0u,
                    &ignored_has, &ignored_scalar, &dead_state
                )) {
                return false;
            }
            out[count++] = (SmCtKeyOutput){
                .key_code = key_code,
                .shift = shift,
                .dead = (dead_state != 0u),
                .scalar = scalar,
            };
        }
    }
    *out_count = count;
    return true;
}

/* Matches `KeyboardLayout.find_output` + `LetterKeys::from_layout`'s `!shift`
 * filter: finds the best-ranked output for `ch` (with `want_dead`), then returns
 * its key code only when it does not require Shift. */
static bool sm_ct_find_unshifted_output(
    const SmCtKeyOutput *outputs,
    size_t count,
    uint32_t ch,
    bool want_dead,
    uint16_t *out_key_code
) {
    bool alphabetic = (ch >= (uint32_t)'a' && ch <= (uint32_t)'z');
    bool found = false;
    SmCtKeyOutput best = { 0u, false, false, 0u };
    uint8_t best_rank = 255u;
    for (size_t i = 0; i < count; i++) {
        if (outputs[i].dead != want_dead || outputs[i].scalar != ch) {
            continue;
        }
        if (alphabetic && outputs[i].shift) {
            continue;
        }
        uint8_t rank = (uint8_t)((sm_ct_is_keypad_key(outputs[i].key_code) ? 2u : 0u)
                                 + (outputs[i].shift ? 1u : 0u));
        if (rank < best_rank) {
            best = outputs[i];
            best_rank = rank;
            found = true;
        }
    }
    if (found && !best.shift) {
        *out_key_code = best.key_code;
        return true;
    }
    return false;
}

static uint16_t sm_ct_resolve_char_key(
    const SmCtKeyOutput *primary,
    size_t primary_count,
    const SmCtKeyOutput *ascii,
    size_t ascii_count,
    uint32_t ch
) {
    uint16_t code = SM_CT_KEY_NONE;
    if (sm_ct_find_unshifted_output(primary, primary_count, ch, false, &code)) {
        return code;
    }
    if (sm_ct_find_unshifted_output(ascii, ascii_count, ch, false, &code)) {
        return code;
    }
    if (sm_ct_find_unshifted_output(primary, primary_count, ch, true, &code)) {
        return code;
    }
    if (sm_ct_find_unshifted_output(ascii, ascii_count, ch, true, &code)) {
        return code;
    }
    if (ch == (uint32_t)'`') {
        return SM_CT_ANSI_GRAVE;
    }
    return SM_CT_KEY_NONE;
}

/* Maps a virtual key code and Shift state to an `SM_EVENT_COMMAND_TAB`
 * `(sub, arg)` pair and whether auto-repeat re-emits it. Matches oracle
 * `src/macos/switcher_tap.rs::switcher_key`. */
static bool sm_ct_map_switcher_key(
    const SmCtLetterKeys *letters,
    int64_t key_code,
    bool shift,
    uint8_t *out_sub,
    uint8_t *out_arg,
    bool *out_repeats
) {
    if (key_code < 0 || key_code >= (int64_t)SM_CT_KEY_NONE) {
        return false;
    }
    uint8_t sub = SM_COMMAND_TAB_SUB_KEY;
    uint8_t arg = 0u;
    bool repeats = false;

    switch (key_code) {
        case 48:
            arg = shift ? SM_SWITCHER_KEY_TAB_BACKWARD : SM_SWITCHER_KEY_TAB_FORWARD;
            repeats = true;
            break;
        case 53:
            arg = SM_SWITCHER_KEY_ESCAPE;
            break;
        case 123:
            arg = SM_SWITCHER_KEY_LEFT;
            repeats = true;
            break;
        case 124:
            arg = SM_SWITCHER_KEY_RIGHT;
            repeats = true;
            break;
        case 125:
            arg = SM_SWITCHER_KEY_DOWN;
            repeats = true;
            break;
        case 126:
            arg = SM_SWITCHER_KEY_UP;
            repeats = true;
            break;
        case 18: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 1u; break;
        case 19: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 2u; break;
        case 20: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 3u; break;
        case 21: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 4u; break;
        case 23: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 5u; break;
        case 22: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 6u; break;
        case 26: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 7u; break;
        case 28: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 8u; break;
        case 25: sub = SM_COMMAND_TAB_SUB_WORKSPACE; arg = 9u; break;
        default: {
            uint16_t code = (uint16_t)key_code;
            if (code == letters->grave) {
                arg = shift ? SM_SWITCHER_KEY_GRAVE_BACKWARD : SM_SWITCHER_KEY_GRAVE_FORWARD;
                repeats = true;
            } else if (code == letters->this_desk) {
                arg = SM_SWITCHER_KEY_THIS_DESK;
            } else if (code == letters->float_key) {
                arg = SM_SWITCHER_KEY_FLOAT;
            } else if (code == letters->left) {
                if (shift) {
                    arg = SM_SWITCHER_KEY_HIDE;
                } else {
                    arg = SM_SWITCHER_KEY_LEFT;
                    repeats = true;
                }
            } else if (code == letters->down) {
                arg = SM_SWITCHER_KEY_DOWN;
                repeats = true;
            } else if (code == letters->up) {
                arg = SM_SWITCHER_KEY_UP;
                repeats = true;
            } else if (code == letters->right) {
                arg = SM_SWITCHER_KEY_RIGHT;
                repeats = true;
            } else if (code == letters->bring) {
                arg = SM_SWITCHER_KEY_BRING;
            } else if (code == letters->quit) {
                arg = SM_SWITCHER_KEY_QUIT;
            } else {
                return false;
            }
            break;
        }
    }

    *out_sub = sub;
    *out_arg = arg;
    *out_repeats = repeats;
    return true;
}

__attribute__((visibility("hidden")))
SmCtTapState sm_ct_tap = {
    .tap = NULL,
    .source = NULL,
    .letters = {
        SM_CT_KEY_NONE, SM_CT_KEY_NONE, SM_CT_KEY_NONE,
        SM_CT_KEY_NONE, SM_CT_KEY_NONE, SM_CT_KEY_NONE,
        SM_CT_KEY_NONE, SM_CT_KEY_NONE, SM_CT_KEY_NONE,
    },
    .has_fingerprint = false,
    .fingerprint_hash = 0u,
    .primary_hash = 0u,
    .ascii_hash = 0u,
    .enabled = false,
    .command_held = false,
};

/* Main thread only. Re-resolves letter keys when the active keyboard layout
 * changed since the last open. An unreadable layout clears every letter key so
 * nothing destructive can land on an unintended key. */
__attribute__((visibility("hidden")))
void sm_ct_refresh_letters(void) {
    TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
    TISInputSourceRef layout = TISCopyCurrentKeyboardLayoutInputSource();
    TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    bool ok = false;

    if (selected == NULL || layout == NULL || ascii == NULL) {
        goto done;
    }

    const uint8_t *typing_bytes = NULL;
    size_t typing_len = 0u;
    int typing_rc = sm_tis_layout_data(selected, &typing_bytes, &typing_len);
    if (typing_rc == 0) {
        typing_rc = sm_tis_layout_data(layout, &typing_bytes, &typing_len);
    }
    const uint8_t *ascii_bytes = NULL;
    size_t ascii_len = 0u;
    int ascii_rc = sm_tis_layout_data(ascii, &ascii_bytes, &ascii_len);
    if (typing_rc <= 0 || ascii_rc <= 0) {
        goto done;
    }

    uint64_t id_hash = SM_FNV1A_OFFSET;
    if (!sm_ct_hash_source_id(selected, &id_hash)
        || !sm_ct_hash_source_id(layout, &id_hash)
        || !sm_ct_hash_source_id(ascii, &id_hash)) {
        goto done;
    }
    uint64_t primary_hash = sm_fnv1a_64(SM_FNV1A_OFFSET, typing_bytes, typing_len);
    uint64_t ascii_hash = sm_fnv1a_64(SM_FNV1A_OFFSET, ascii_bytes, ascii_len);

    if (sm_ct_tap.has_fingerprint
        && sm_ct_tap.fingerprint_hash == id_hash
        && sm_ct_tap.primary_hash == primary_hash
        && sm_ct_tap.ascii_hash == ascii_hash) {
        ok = true;
        goto done;
    }

    SmCtKeyOutput primary_out[SM_VIRTUAL_KEY_COUNT * 2u];
    SmCtKeyOutput ascii_out[SM_VIRTUAL_KEY_COUNT * 2u];
    size_t primary_count = 0u;
    size_t ascii_count = 0u;
    UInt32 keyboard_type = (UInt32)LMGetKbdType();
    if (!sm_ct_collect_outputs(typing_bytes, keyboard_type, primary_out, &primary_count)
        || !sm_ct_collect_outputs(ascii_bytes, keyboard_type, ascii_out, &ascii_count)) {
        goto done;
    }

    sm_ct_tap.letters = (SmCtLetterKeys){
        .grave = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'`'),
        .this_desk = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'d'),
        .float_key = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'f'),
        .left = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'h'),
        .down = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'j'),
        .up = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'k'),
        .right = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'l'),
        .bring = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'m'),
        .quit = sm_ct_resolve_char_key(primary_out, primary_count, ascii_out, ascii_count, (uint32_t)'q'),
    };
    sm_ct_tap.has_fingerprint = true;
    sm_ct_tap.fingerprint_hash = id_hash;
    sm_ct_tap.primary_hash = primary_hash;
    sm_ct_tap.ascii_hash = ascii_hash;
    ok = true;

done:
    if (!ok) {
        sm_ct_tap.letters = sm_ct_letters_empty();
        sm_ct_tap.has_fingerprint = false;
    }
    if (selected != NULL) {
        CFRelease(selected);
    }
    if (layout != NULL) {
        CFRelease(layout);
    }
    if (ascii != NULL) {
        CFRelease(ascii);
    }
}

/* Switcher keys that unconditionally close the open switcher (`Switcher.key`). */
static bool sm_ct_is_terminal_key(uint8_t sub, uint8_t arg) {
    return sub == SM_COMMAND_TAB_SUB_KEY
        && (arg == SM_SWITCHER_KEY_ESCAPE || arg == SM_SWITCHER_KEY_BRING);
}

/* Clears the atomic intercepting flag BEFORE calling `CGEventTapEnable(..., false)`
 * so the echo `kCGEventTapDisabledByUserInput` on macOS 26 is ignored and any
 * subsequent event in the same AppKit pump passes straight through. */
static void sm_ct_tap_stop_intercepting(void) {
    atomic_store_explicit(&sm_ct_tap.enabled, false, memory_order_release);
    sm_ct_tap.command_held = false;
    if (sm_ct_tap.tap != NULL) {
        CGEventTapEnable(sm_ct_tap.tap, false);
    }
}

static CGEventRef sm_ct_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    (void)user_info;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        /* Ignore the echo of our own `CGEventTapEnable(tap, false)` (macOS 26
         * sends `TapDisabledByUserInput` on every disable call). */
        if (!atomic_exchange_explicit(&sm_ct_tap.enabled, false, memory_order_acq_rel)) {
            return event;
        }
        sm_ct_tap.command_held = false;
        uint8_t reason = (type == kCGEventTapDisabledByTimeout)
            ? SM_COMMAND_TAB_DISABLE_TIMEOUT
            : SM_COMMAND_TAB_DISABLE_USER;
        sm_ct_push_event(SM_COMMAND_TAB_SUB_TAP_DISABLED, reason);
        return event;
    }
    if (!atomic_load_explicit(&sm_ct_tap.enabled, memory_order_acquire) || event == NULL) {
        return event;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    if (type == kCGEventFlagsChanged) {
        bool cmd_now = (flags & kCGEventFlagMaskCommand) != 0;
        if (sm_ct_tap.command_held && !cmd_now) {
            sm_ct_tap_stop_intercepting();
            sm_ct_push_event(SM_COMMAND_TAB_SUB_COMMAND_UP, 0u);
        } else if (cmd_now) {
            sm_ct_tap.command_held = true;
        }
        /* Never swallow modifier transitions. */
        return event;
    }
    if (type != kCGEventKeyDown) {
        return event;
    }
    /* Every switcher key requires Command without Option or Control. */
    if ((flags & kCGEventFlagMaskCommand) == 0
        || (flags & (kCGEventFlagMaskAlternate | kCGEventFlagMaskControl)) != 0) {
        return event;
    }
    int64_t key_code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    bool shift = (flags & kCGEventFlagMaskShift) != 0;
    uint8_t sub = 0u;
    uint8_t arg = 0u;
    bool repeats = false;
    if (!sm_ct_map_switcher_key(&sm_ct_tap.letters, key_code, shift, &sub, &arg, &repeats)) {
        return event;
    }
    bool is_repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
    if (!is_repeat || repeats) {
        if (sm_ct_is_terminal_key(sub, arg)) {
            sm_ct_tap_stop_intercepting();
        }
        sm_ct_push_event(sub, arg);
    }
    return NULL; /* swallow matched switcher key */
}

__attribute__((visibility("hidden")))
void sm_ct_tap_destroy(void) {
    sm_ct_tap_stop_intercepting();
    if (sm_ct_tap.source != NULL) {
        CFRunLoopRef main_loop = CFRunLoopGetMain();
        if (main_loop != NULL) {
            CFRunLoopRemoveSource(main_loop, sm_ct_tap.source, kCFRunLoopCommonModes);
        }
        CFRelease(sm_ct_tap.source);
        sm_ct_tap.source = NULL;
    }
    if (sm_ct_tap.tap != NULL) {
        CFMachPortInvalidate(sm_ct_tap.tap);
        CFRelease(sm_ct_tap.tap);
        sm_ct_tap.tap = NULL;
    }
    sm_ct_tap.letters = sm_ct_letters_empty();
    sm_ct_tap.has_fingerprint = false;
}

__attribute__((visibility("hidden")))
bool sm_ct_tap_create_disabled(void) {
    if (sm_ct_tap.tap != NULL && sm_ct_tap.source != NULL) {
        return true;
    }
    if (sm_ct_tap.tap != NULL || sm_ct_tap.source != NULL) {
        sm_ct_tap_destroy();
    }
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventFlagsChanged);
    CFMachPortRef tap = CGEventTapCreate(
        kCGHIDEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        sm_ct_tap_callback,
        NULL
    );
    if (tap == NULL) {
        return false;
    }
    /* Always start disabled; enabled solely while the switcher is open. */
    CGEventTapEnable(tap, false);
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopRef main_loop = CFRunLoopGetMain();
    if (source == NULL || main_loop == NULL) {
        if (source != NULL) {
            CFRelease(source);
        }
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return false;
    }
    sm_ct_tap.tap = tap;
    sm_ct_tap.source = source;
    atomic_store_explicit(&sm_ct_tap.enabled, false, memory_order_release);
    sm_ct_tap.command_held = false;
    CFRunLoopAddSource(main_loop, source, kCFRunLoopCommonModes);
    return true;
}

SM_TEST_HOOK int32_t spaceman_mac_test_command_tab_key(
    const uint16_t *letters,
    uint64_t letters_len,
    int64_t key_code,
    uint8_t shift,
    uint8_t *out_sub,
    uint8_t *out_arg,
    uint8_t *out_repeats
) {
    if (letters == NULL || letters_len != SM_CT_LETTER_COUNT
        || out_sub == NULL || out_arg == NULL || out_repeats == NULL) {
        return SM_ERR_INVALID;
    }
    *out_sub = 0u;
    *out_arg = 0u;
    *out_repeats = 0u;
    SmCtLetterKeys table = {
        .grave = letters[0],
        .this_desk = letters[1],
        .float_key = letters[2],
        .left = letters[3],
        .down = letters[4],
        .up = letters[5],
        .right = letters[6],
        .bring = letters[7],
        .quit = letters[8],
    };
    bool repeats = false;
    if (!sm_ct_map_switcher_key(&table, key_code, shift != 0u, out_sub, out_arg, &repeats)) {
        return SM_ERR_NOT_FOUND;
    }
    *out_repeats = repeats ? 1u : 0u;
    return SM_OK;
}

static bool sm_ct_test_read_outputs(
    SmReader *r,
    SmCtKeyOutput **out_items,
    size_t *out_count,
    int32_t *out_err
) {
    *out_items = NULL;
    *out_count = 0u;
    uint32_t count = 0u;
    if (!sm_read_u32(r, &count) || count > 512u || count > sm_reader_remaining(r) / 7u) {
        *out_err = SM_ERR_INVALID;
        return false;
    }
    if (count == 0u) {
        return true;
    }
    SmCtKeyOutput *items = (SmCtKeyOutput *)calloc((size_t)count, sizeof(SmCtKeyOutput));
    if (items == NULL) {
        *out_err = SM_ERR_FAILED;
        return false;
    }
    for (uint32_t i = 0u; i < count; i++) {
        uint16_t key_code = 0u;
        uint8_t flags = 0u;
        uint32_t scalar = 0u;
        if (!sm_read_u16(r, &key_code)
            || !sm_read_u8(r, &flags)
            || (flags & (uint8_t)~(SM_KEY_FLAG_SHIFT | SM_KEY_FLAG_DEAD)) != 0u
            || !sm_read_u32(r, &scalar)) {
            free(items);
            *out_err = SM_ERR_INVALID;
            return false;
        }
        items[i] = (SmCtKeyOutput){
            .key_code = key_code,
            .shift = (flags & SM_KEY_FLAG_SHIFT) != 0u,
            .dead = (flags & SM_KEY_FLAG_DEAD) != 0u,
            .scalar = scalar,
        };
    }
    *out_items = items;
    *out_count = (size_t)count;
    return true;
}

SM_TEST_HOOK int32_t spaceman_mac_test_command_tab_resolve_keys(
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

    SmCtKeyOutput *primary = NULL;
    size_t primary_count = 0u;
    SmCtKeyOutput *ascii = NULL;
    size_t ascii_count = 0u;
    int32_t err = SM_ERR_INVALID;
    if (!sm_ct_test_read_outputs(&r, &primary, &primary_count, &err)) {
        return err;
    }
    if (!sm_ct_test_read_outputs(&r, &ascii, &ascii_count, &err)) {
        free(primary);
        return err;
    }

    uint32_t query_count = 0u;
    if (!sm_read_u32(&r, &query_count)
        || query_count > 256u
        || query_count > sm_reader_remaining(&r) / 4u
        || sm_reader_remaining(&r) != (size_t)query_count * 4u) {
        free(primary);
        free(ascii);
        return SM_ERR_INVALID;
    }

    uint64_t need = (uint64_t)query_count * 2ull;
    *out_len = need;
    if (need > out_cap) {
        free(primary);
        free(ascii);
        return SM_ERR_BUFFER_TOO_SMALL;
    }
    if (need > 0u && out == NULL) {
        free(primary);
        free(ascii);
        return SM_ERR_INVALID;
    }

    for (uint32_t i = 0u; i < query_count; i++) {
        uint32_t ch = 0u;
        if (!sm_read_u32(&r, &ch)) {
            free(primary);
            free(ascii);
            return SM_ERR_INVALID;
        }
        uint16_t code = sm_ct_resolve_char_key(primary, primary_count, ascii, ascii_count, ch);
        size_t off = (size_t)i * 2u;
        out[off] = (uint8_t)(code & 0xffu);
        out[off + 1u] = (uint8_t)((code >> 8) & 0xffu);
    }
    free(primary);
    free(ascii);
    return SM_OK;
}
