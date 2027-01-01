/* Carbon global hotkeys, TIS keyboard layout snapshot, passive Option/Command key tap,
 * active cross-app Option-click guard, Secure Event Input inspection, and safety-only
 * Command-Tab symbolic hotkey restoration.
 *
 * Ports oracle `src/hotkeys.rs`, `src/keyboard_layout.rs`, `src/macos/keys.rs`,
 * `src/macos/option_click.rs`, `src/option_click.rs`, `src/macos/secure_input.rs`,
 * and `src/macos/symbolic_hotkeys.rs` (read-only status and restore path).
 *
 * Parity contract: the Option-click strip rule in section 4 is the live C
 * counterpart of the pure-Blood reference spec in
 * `pkg/spaceman/input/option_click.blood`, kept in lockstep by
 * `pkg/spaceman/macos/native_tests.blood`. The C copy exists because
 * `CGEventTap` callbacks must decide synchronously on the tap thread; Blood
 * v0.0.27 `@c_fn`/`@export` cannot hold mutable Blood state without
 * `std.Unsafe` or accept `Vec`/`str` directly (see `docs/blood-gaps.md`).
 *
 * Privacy invariant: never reads typed characters, never logs window titles or
 * `AXDocument` values, and never places them in any payload.
 */
#include "input/input_shared.h"
#include "spaceman_mac_test.h"

__attribute__((visibility("hidden")))
uint32_t sm_in_carbon_modifiers(CGEventFlags flags) {
    uint32_t out = 0;
    if ((flags & kCGEventFlagMaskCommand) != 0) {
        out |= SM_CARBON_COMMAND;
    }
    if ((flags & kCGEventFlagMaskShift) != 0) {
        out |= SM_CARBON_SHIFT;
    }
    if ((flags & kCGEventFlagMaskAlternate) != 0) {
        out |= SM_CARBON_OPTION;
    }
    if ((flags & kCGEventFlagMaskControl) != 0) {
        out |= SM_CARBON_CONTROL;
    }
    return out;
}

__attribute__((visibility("hidden")))
uint8_t sm_in_option_side_from_flags(CGEventFlags flags) {
    if ((flags & kCGEventFlagMaskAlternate) == 0) {
        return (uint8_t)SM_OPTION_SIDE_NONE;
    }
    bool left = (flags & SM_DEVICE_LALT_MASK) != 0;
    bool right = (flags & SM_DEVICE_RALT_MASK) != 0;
    if (left && right) {
        return (uint8_t)SM_OPTION_SIDE_BOTH;
    }
    if (left) {
        return (uint8_t)SM_OPTION_SIDE_LEFT;
    }
    if (right) {
        return (uint8_t)SM_OPTION_SIDE_RIGHT;
    }
    return (uint8_t)SM_OPTION_SIDE_UNKNOWN;
}

__attribute__((visibility("hidden")))
bool sm_in_option_key_matches(uint8_t option_key, uint8_t side) {
    if (option_key == SM_OPTION_KEY_BOTH) {
        return side != SM_OPTION_SIDE_NONE;
    }
    if (option_key == SM_OPTION_KEY_LEFT) {
        return side == SM_OPTION_SIDE_LEFT;
    }
    if (option_key == SM_OPTION_KEY_RIGHT) {
        return side == SM_OPTION_SIDE_RIGHT;
    }
    return false;
}

__attribute__((visibility("hidden")))
void sm_in_push_key_event(
    uint8_t sub,
    uint32_t key_code,
    uint32_t modifiers,
    uint8_t option_side
) {
    uint8_t payload[10];
    payload[0] = sub;
    sm_in_put_u32_le(payload + 1, key_code);
    sm_in_put_u32_le(payload + 5, modifiers);
    payload[9] = option_side;
    (void)sm_event_push(SM_EVENT_KEY, 0, payload, (uint32_t)sizeof(payload), false);
}

/* ========================================================================= */
/* 5. Secure Event Input (thread-safe, read-only)                            */
/* ========================================================================= */

static bool sm_secure_input_holder_pid(int32_t *out_pid) {
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (root == IO_OBJECT_NULL) {
        return false;
    }
    CFTypeRef raw = IORegistryEntryCreateCFProperty(
        root, CFSTR("IOConsoleUsers"), kCFAllocatorDefault, 0
    );
    (void)IOObjectRelease(root);
    if (raw == NULL) {
        return false;
    }
    if (CFGetTypeID(raw) != CFArrayGetTypeID()) {
        CFRelease(raw);
        return false;
    }

    CFArrayRef users = (CFArrayRef)raw;
    int64_t self_uid = (int64_t)getuid();
    bool found = false;
    CFIndex count = CFArrayGetCount(users);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(users, i);
        if (item == NULL || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef user = (CFDictionaryRef)item;
        int64_t pid = 0;
        if (!sm_in_cf_dict_i64(user, CFSTR("kCGSSessionSecureInputPID"), &pid)) {
            continue;
        }
        int64_t owner_uid = 0;
        if (sm_in_cf_dict_i64(user, CFSTR("kCGSSessionUserIDKey"), &owner_uid)
            && owner_uid != self_uid) {
            continue;
        }
        if (pid > 0 && pid <= (int64_t)INT32_MAX) {
            *out_pid = (int32_t)pid;
            found = true;
        }
        break;
    }

    CFRelease(raw);
    return found;
}

/* Outermost `.app` bundle stem in `path`, else the final path component (matches oracle). */
static bool sm_app_name_from_path(
    const char *path,
    size_t len,
    const char **out_ptr,
    size_t *out_len
) {
    const char *last_ptr = NULL;
    size_t last_len = 0;
    size_t i = 0;
    while (i < len) {
        while (i < len && path[i] == '/') {
            i++;
        }
        size_t start = i;
        while (i < len && path[i] != '/') {
            i++;
        }
        size_t comp_len = i - start;
        if (comp_len == 0) {
            continue;
        }
        if (comp_len > 4 && memcmp(path + start + comp_len - 4, ".app", 4) == 0) {
            *out_ptr = path + start;
            *out_len = comp_len - 4;
            return true;
        }
        last_ptr = path + start;
        last_len = comp_len;
    }
    if (last_ptr != NULL && last_len > 0) {
        *out_ptr = last_ptr;
        *out_len = last_len;
        return true;
    }
    return false;
}

uint8_t spaceman_mac_secure_input_enabled(void) {
    return IsSecureEventInputEnabled() != 0 ? 1u : 0u;
}

int32_t spaceman_mac_secure_input(uint8_t *out, uint64_t out_cap, uint64_t *out_len) {
    if (out_len == NULL) {
        return SM_ERR_INVALID;
    }
    *out_len = 0;

    bool enabled = (IsSecureEventInputEnabled() != 0);
    bool has_holder = false;
    int32_t pid = 0;
    char path_buf[PROC_PIDPATHINFO_MAXSIZE];
    const char *name_ptr = NULL;
    size_t name_len = 0;
    bool has_name = false;

    if (enabled && sm_secure_input_holder_pid(&pid)) {
        has_holder = true;
        int n = proc_pidpath((int)pid, path_buf, (uint32_t)sizeof(path_buf));
        if (n > 0 && (size_t)n <= sizeof(path_buf)
            && sm_is_valid_utf8((const uint8_t *)path_buf, (size_t)n)) {
            has_name = sm_app_name_from_path(path_buf, (size_t)n, &name_ptr, &name_len);
        }
    }

    SmBuf *b = sm_pending_begin(false);
    if (b == NULL) {
        return SM_ERR_FAILED;
    }
    sm_buf_put_header(b, (uint16_t)SM_WIRE_SECURE_INPUT);
    sm_buf_put_u8(b, enabled ? 1u : 0u);
    sm_buf_put_u8(b, has_holder ? 1u : 0u);
    sm_buf_put_i32(b, has_holder ? pid : 0);
    sm_buf_put_opt_str(b, name_ptr, name_len, has_holder && has_name);
    return sm_pending_finish(b, out, out_cap, out_len);
}

/* ========================================================================= */
/* 6. Safety-only Command-Tab symbolic hotkey restore (thread-safe)          */
/* ========================================================================= */

static void *sm_skylight_symbol(const char *name) {
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (sym != NULL) {
        return sym;
    }
    static void *s_handle = NULL;
    static dispatch_once_t s_open_once;
    dispatch_once(&s_open_once, ^{
        s_handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        );
    });
    if (s_handle == NULL) {
        return NULL;
    }
    return dlsym(s_handle, name);
}

const SmSkyLightHotKeys *sm_skylight_hotkeys(void) {
    static SmSkyLightHotKeys s_fns = { NULL, NULL };
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        s_fns.set_enabled = (SmCGSSetSymbolicHotKeyEnabledFn)sm_skylight_symbol(
            "CGSSetSymbolicHotKeyEnabled"
        );
        s_fns.is_enabled = (SmCGSIsSymbolicHotKeyEnabledFn)sm_skylight_symbol(
            "CGSIsSymbolicHotKeyEnabled"
        );
    });
    if (s_fns.set_enabled == NULL || s_fns.is_enabled == NULL) {
        return NULL;
    }
    return &s_fns;
}

typedef int32_t (*SmRestoreSetFn)(void *context, uint32_t hotkey, bool enabled);
typedef bool (*SmRestoreIsFn)(void *context, uint32_t hotkey);

static int32_t sm_restore_command_tab_ctx(
    SmRestoreSetFn set_fn,
    SmRestoreIsFn is_fn,
    void *context,
    uint32_t *out_hotkey,
    int32_t *out_cg_status
) {
    if (out_hotkey != NULL) {
        *out_hotkey = 0u;
    }
    if (out_cg_status != NULL) {
        *out_cg_status = 0;
    }
    if (set_fn == NULL || is_fn == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    /* Safety-only: always restores both symbolic hotkeys to `true` independently,
     * never stopping after a failure on hotkey 1 and never disabling them. */
    const uint32_t hotkeys[2] = { SM_SYMBOLIC_COMMAND_TAB, SM_SYMBOLIC_COMMAND_SHIFT_TAB };
    bool had_failure = false;
    uint32_t first_hk = 0u;
    int32_t first_status = 0;
    for (size_t i = 0; i < 2u; i++) {
        int32_t status = set_fn(context, hotkeys[i], true);
        if (status != 0 && !had_failure) {
            had_failure = true;
            first_hk = hotkeys[i];
            first_status = status;
        }
    }
    if (had_failure) {
        if (out_hotkey != NULL) {
            *out_hotkey = first_hk;
        }
        if (out_cg_status != NULL) {
            *out_cg_status = first_status;
        }
        return SM_ERR_FAILED;
    }
    bool forward_on = is_fn(context, SM_SYMBOLIC_COMMAND_TAB);
    bool backward_on = is_fn(context, SM_SYMBOLIC_COMMAND_SHIFT_TAB);
    if (!forward_on || !backward_on) {
        if (out_hotkey != NULL) {
            *out_hotkey = !forward_on ? SM_SYMBOLIC_COMMAND_TAB : SM_SYMBOLIC_COMMAND_SHIFT_TAB;
        }
        return SM_RESTORE_READBACK_OFF;
    }
    return SM_OK;
}

static int32_t sm_restore_call_set(void *context, uint32_t hotkey, bool enabled) {
    const SmSkyLightHotKeys *fns = (const SmSkyLightHotKeys *)context;
    return fns->set_enabled(hotkey, enabled);
}

static bool sm_restore_call_is(void *context, uint32_t hotkey) {
    const SmSkyLightHotKeys *fns = (const SmSkyLightHotKeys *)context;
    return fns->is_enabled(hotkey);
}

int32_t sm_restore_command_tab_with(
    SmCGSSetSymbolicHotKeyEnabledFn set_fn,
    SmCGSIsSymbolicHotKeyEnabledFn is_fn,
    uint32_t *out_hotkey,
    int32_t *out_cg_status
) {
    if (set_fn == NULL || is_fn == NULL) {
        return sm_restore_command_tab_ctx(NULL, NULL, NULL, out_hotkey, out_cg_status);
    }
    SmSkyLightHotKeys fns = { .set_enabled = set_fn, .is_enabled = is_fn };
    return sm_restore_command_tab_ctx(
        sm_restore_call_set, sm_restore_call_is, &fns, out_hotkey, out_cg_status
    );
}

int32_t spaceman_mac_command_tab_enabled(void) {
    const SmSkyLightHotKeys *fns = sm_skylight_hotkeys();
    if (fns == NULL) {
        return -1;
    }
    return (fns->is_enabled(SM_SYMBOLIC_COMMAND_TAB)
            && fns->is_enabled(SM_SYMBOLIC_COMMAND_SHIFT_TAB))
        ? 1
        : 0;
}

int32_t spaceman_mac_restore_command_tab(uint32_t *out_hotkey, int32_t *out_cg_error) {
    const SmSkyLightHotKeys *fns = sm_skylight_hotkeys();
    return sm_restore_command_tab_with(
        fns != NULL ? fns->set_enabled : NULL,
        fns != NULL ? fns->is_enabled : NULL,
        out_hotkey,
        out_cg_error
    );
}

static bool sm_test_secure_true(void) {
    return true;
}

static bool sm_test_secure_false(void) {
    return false;
}

SM_TEST_HOOK int32_t spaceman_mac_test_input_pure(
    uint8_t mode,
    uint64_t a,
    uint64_t b,
    const uint8_t *path,
    uint64_t path_len,
    uint8_t *out,
    uint64_t out_cap,
    uint64_t *out_val
) {
    if (out_val == NULL) {
        return SM_ERR_INVALID;
    }
    *out_val = 0u;
    if (mode == 0u) {
        *out_val = (uint64_t)sm_in_carbon_modifiers((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 1u) {
        bool option_down = false;
        bool command_up = false;
        uint32_t now = (uint32_t)b;
        sm_in_flags_changed((uint32_t)a, now, &option_down, &command_up);
        *out_val = (option_down ? 1ull : 0ull)
            | (command_up ? 2ull : 0ull)
            | (option_down ? ((uint64_t)now << 32) : 0ull);
        return SM_OK;
    }
    if (mode == 2u) {
        if (path_len > 0u && path == NULL) {
            return SM_ERR_INVALID;
        }
        const char *name_ptr = NULL;
        size_t name_len = 0u;
        if (!sm_app_name_from_path((const char *)path, (size_t)path_len, &name_ptr, &name_len)) {
            return SM_ERR_NOT_FOUND;
        }
        *out_val = (uint64_t)name_len;
        if ((uint64_t)name_len > out_cap) {
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (name_len > 0u) {
            if (out == NULL) {
                return SM_ERR_INVALID;
            }
            memcpy(out, name_ptr, name_len);
        }
        return SM_OK;
    }
    if (mode == 3u) {
        *out_val = (uint64_t)sm_in_strip_option_flag((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 4u) {
        *out_val = (uint64_t)sm_in_option_side_from_flags((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 5u) {
        if (a > (uint64_t)UINT8_MAX || b > (uint64_t)UINT8_MAX) {
            return SM_ERR_INVALID;
        }
        *out_val = sm_in_option_key_matches((uint8_t)a, (uint8_t)b) ? 1ull : 0ull;
        return SM_OK;
    }
    if (mode == 6u) {
        if (a > (uint64_t)UINT32_MAX) {
            return SM_ERR_INVALID;
        }
        *out_val = sm_in_is_sided_option_chord((uint32_t)a) ? 1ull : 0ull;
        return SM_OK;
    }
    if (mode == 7u) {
        if (path == NULL && path_len > 0u) {
            return SM_ERR_INVALID;
        }
        SmReader r;
        sm_reader_init(&r, path, (size_t)path_len);
        uint8_t option_key = 0u;
        uint32_t entry_count = 0u;
        if (!sm_read_u8(&r, &option_key)
            || option_key > SM_OPTION_KEY_RIGHT
            || !sm_read_u32(&r, &entry_count)) {
            return SM_ERR_INVALID;
        }
        if (entry_count > sm_reader_remaining(&r) / 12u) {
            return SM_ERR_INVALID;
        }
        SmHotkeyTapEntry *entries = NULL;
        if (entry_count > 0u) {
            entries = (SmHotkeyTapEntry *)calloc((size_t)entry_count, sizeof(SmHotkeyTapEntry));
            if (entries == NULL) {
                return SM_ERR_FAILED;
            }
        }
        for (uint32_t i = 0u; i < entry_count; i++) {
            if (!sm_read_u32(&r, &entries[i].id)
                || !sm_read_u32(&r, &entries[i].key_code)
                || !sm_read_u32(&r, &entries[i].modifiers)) {
                free(entries);
                return SM_ERR_INVALID;
            }
        }
        uint32_t step_count = 0u;
        if (!sm_read_u32(&r, &step_count) || step_count > sm_reader_remaining(&r) / 13u) {
            free(entries);
            return SM_ERR_INVALID;
        }
        uint64_t need = (uint64_t)step_count * 5ull;
        *out_val = need;
        if (need > out_cap) {
            free(entries);
            return SM_ERR_BUFFER_TOO_SMALL;
        }
        if (need > 0u && out == NULL) {
            free(entries);
            return SM_ERR_INVALID;
        }
        uint64_t swallowed[2] = { 0ULL, 0ULL };
        for (uint32_t i = 0u; i < step_count; i++) {
            uint32_t key_code = 0u;
            uint64_t flags = 0ull;
            uint8_t step_flags = 0u;
            if (!sm_read_u32(&r, &key_code)
                || !sm_read_u64(&r, &flags)
                || !sm_read_u8(&r, &step_flags)
                || (step_flags & 0xF0u) != 0u) {
                free(entries);
                return SM_ERR_INVALID;
            }
            if ((step_flags & 0x08u) != 0u) {
                swallowed[0] = 0ULL;
                swallowed[1] = 0ULL;
            }
            bool is_key_up = (step_flags & 0x01u) != 0u;
            bool autorepeat = (step_flags & 0x02u) != 0u;
            bool secure = (step_flags & 0x04u) != 0u;
            uint32_t matched_id = 0u;
            uint8_t decision = sm_in_hotkey_tap_decide(
                entries,
                (size_t)entry_count,
                option_key,
                key_code,
                (CGEventFlags)flags,
                is_key_up,
                autorepeat,
                secure ? sm_test_secure_true : sm_test_secure_false,
                swallowed,
                &matched_id
            );
            size_t off = (size_t)i * 5u;
            out[off] = decision;
            sm_in_put_u32_le(out + off + 1u, matched_id);
        }
        free(entries);
        if (sm_reader_remaining(&r) != 0u) {
            return SM_ERR_INVALID;
        }
        return SM_OK;
    }
    return SM_ERR_INVALID;
}

typedef struct SmTestRestoreMock {
    uint8_t fail_mask;
    uint8_t readback_mask;
    uint8_t call_mask;
    int32_t fail_code_1;
    int32_t fail_code_2;
} SmTestRestoreMock;

static int32_t sm_test_restore_set(void *context, uint32_t hotkey, bool enabled) {
    SmTestRestoreMock *mock = (SmTestRestoreMock *)context;
    if (!enabled) {
        return -1;
    }
    if (hotkey == SM_SYMBOLIC_COMMAND_TAB) {
        mock->call_mask |= 1u;
        return (mock->fail_mask & 1u) != 0u ? mock->fail_code_1 : 0;
    }
    if (hotkey == SM_SYMBOLIC_COMMAND_SHIFT_TAB) {
        mock->call_mask |= 2u;
        return (mock->fail_mask & 2u) != 0u ? mock->fail_code_2 : 0;
    }
    return -1;
}

static bool sm_test_restore_is(void *context, uint32_t hotkey) {
    SmTestRestoreMock *mock = (SmTestRestoreMock *)context;
    if (hotkey == SM_SYMBOLIC_COMMAND_TAB) {
        mock->call_mask |= 4u;
        return (mock->readback_mask & 1u) != 0u;
    }
    if (hotkey == SM_SYMBOLIC_COMMAND_SHIFT_TAB) {
        mock->call_mask |= 8u;
        return (mock->readback_mask & 2u) != 0u;
    }
    return false;
}

SM_TEST_HOOK int32_t spaceman_mac_test_restore_command_tab(
    uint8_t fail_mask,
    int32_t fail_code_1,
    int32_t fail_code_2,
    uint8_t readback_mask,
    uint8_t *out_call_mask,
    uint32_t *out_hotkey,
    int32_t *out_cg_error
) {
    if (out_call_mask == NULL || out_hotkey == NULL || out_cg_error == NULL) {
        return SM_ERR_INVALID;
    }
    *out_call_mask = 0u;
    if ((fail_mask & (uint8_t)~0x07u) != 0u || (readback_mask & (uint8_t)~0x03u) != 0u) {
        return SM_ERR_INVALID;
    }
    if (((fail_mask & 1u) != 0u && fail_code_1 == 0)
        || ((fail_mask & 2u) != 0u && fail_code_2 == 0)) {
        return SM_ERR_INVALID;
    }
    if ((fail_mask & 4u) != 0u) {
        return sm_restore_command_tab_with(NULL, NULL, out_hotkey, out_cg_error);
    }
    SmTestRestoreMock mock = {
        .fail_mask = fail_mask,
        .readback_mask = readback_mask,
        .call_mask = 0u,
        .fail_code_1 = fail_code_1,
        .fail_code_2 = fail_code_2,
    };
    int32_t rc = sm_restore_command_tab_ctx(
        sm_test_restore_set, sm_test_restore_is, &mock, out_hotkey, out_cg_error
    );
    *out_call_mask = mock.call_mask;
    return rc;
}
