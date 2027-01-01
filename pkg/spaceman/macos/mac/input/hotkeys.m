/* Carbon global hotkeys and active sided-Option `CGEventTap` (main thread only).
 *
 * Ports oracle `src/hotkeys.rs`. See `input.m` for module-wide privacy invariants.
 */
#include "input/input_shared.h"

/* Active sided-Option hotkey tap decisions. */
#define SM_HOTKEY_TAP_PASS    0u
#define SM_HOTKEY_TAP_SWALLOW 1u
#define SM_HOTKEY_TAP_FIRE    2u

/* Carbon hotkey signature matching oracle `src/hotkeys.rs` (shared constants in `internal.h`). */
#define SM_HOTKEY_SIGNATURE ((OSType)0x53504D4Eu) /* 'SPMN' */

/* ========================================================================= */
/* 1. Carbon global hotkeys + active sided-Option tap (main thread only)     */
/* ========================================================================= */

typedef struct SmHotkeyTapState {
    SmTapThread base;
    uint8_t option_key;
    SmHotkeyTapEntry *entries;
    size_t entry_count;
    uint64_t swallowed[2];
} SmHotkeyTapState;

static inline bool sm_swallowed_get(const uint64_t swallowed[2], uint32_t key_code) {
    return key_code < 128u && (swallowed[key_code >> 6] & (1ULL << (key_code & 63u))) != 0ULL;
}

static inline void sm_swallowed_set(uint64_t swallowed[2], uint32_t key_code) {
    if (key_code < 128u) {
        swallowed[key_code >> 6] |= (1ULL << (key_code & 63u));
    }
}

static inline void sm_swallowed_clear(uint64_t swallowed[2], uint32_t key_code) {
    if (key_code < 128u) {
        swallowed[key_code >> 6] &= ~(1ULL << (key_code & 63u));
    }
}

static bool sm_is_secure_input_live(void) {
    return IsSecureEventInputEnabled() != 0;
}

__attribute__((visibility("hidden")))
uint8_t sm_in_hotkey_tap_decide(
    const SmHotkeyTapEntry *entries,
    size_t count,
    uint8_t option_key,
    uint32_t key_code,
    CGEventFlags flags,
    bool is_key_up,
    bool autorepeat,
    bool (*is_secure)(void),
    uint64_t swallowed[2],
    uint32_t *out_id
) {
    if (out_id != NULL) {
        *out_id = 0u;
    }
    if (is_key_up) {
        if (sm_swallowed_get(swallowed, key_code)) {
            sm_swallowed_clear(swallowed, key_code);
            return (uint8_t)SM_HOTKEY_TAP_SWALLOW;
        }
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    if (autorepeat && sm_swallowed_get(swallowed, key_code)) {
        return (uint8_t)SM_HOTKEY_TAP_SWALLOW;
    }
    if (!autorepeat) {
        sm_swallowed_clear(swallowed, key_code);
    }
    if ((flags & kCGEventFlagMaskAlternate) == 0) {
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    uint32_t mods = sm_in_carbon_modifiers(flags);
    if (!sm_in_is_sided_option_chord(mods)) {
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    bool matched = false;
    uint32_t matched_id = 0u;
    for (size_t i = 0; i < count; i++) {
        if (entries[i].key_code == key_code && entries[i].modifiers == mods) {
            matched = true;
            matched_id = entries[i].id;
            break;
        }
    }
    if (!matched) {
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    uint8_t side = sm_in_option_side_from_flags(flags);
    if (!sm_in_option_key_matches(option_key, side)) {
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    if (is_secure != NULL && is_secure()) {
        return (uint8_t)SM_HOTKEY_TAP_PASS;
    }
    if (autorepeat) {
        /* Do not mark swallowed here: if the initial keyDown reached the app (for example, the
         * key was held before Option went down), its matching keyUp must still pass through. */
        return (uint8_t)SM_HOTKEY_TAP_SWALLOW;
    }
    sm_swallowed_set(swallowed, key_code);
    if (out_id != NULL) {
        *out_id = matched_id;
    }
    return (uint8_t)SM_HOTKEY_TAP_FIRE;
}

static SmHotkeyTapState *g_hotkey_tap = NULL;

static CGEventRef sm_hotkey_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    SmHotkeyTapState *state = (SmHotkeyTapState *)user_info;
    if (state == NULL || atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
        return event;
    }
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        state->swallowed[0] = 0ULL;
        state->swallowed[1] = 0ULL;
        if (state->base.tap != NULL
            && !atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
            CGEventTapEnable(state->base.tap, true);
        }
        uint8_t sub = (type == kCGEventTapDisabledByTimeout)
            ? (uint8_t)SM_KEY_SUB_TAP_DISABLED_TIMEOUT
            : (uint8_t)SM_KEY_SUB_TAP_DISABLED_USER;
        sm_in_push_key_event(sub, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
        return event;
    }
    if ((type != kCGEventKeyDown && type != kCGEventKeyUp) || event == NULL) {
        return event;
    }
    int64_t raw_code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (raw_code < 0 || raw_code > (int64_t)UINT32_MAX) {
        return event;
    }
    bool is_key_up = (type == kCGEventKeyUp);
    bool autorepeat = !is_key_up
        && (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0);
    uint32_t matched_id = 0u;
    uint8_t decision = sm_in_hotkey_tap_decide(
        state->entries,
        state->entry_count,
        state->option_key,
        (uint32_t)raw_code,
        CGEventGetFlags(event),
        is_key_up,
        autorepeat,
        sm_is_secure_input_live,
        state->swallowed,
        &matched_id
    );
    if (decision == SM_HOTKEY_TAP_FIRE) {
        uint8_t payload[4];
        sm_in_put_u32_le(payload, matched_id);
        (void)sm_event_push(SM_EVENT_HOTKEY, 0, payload, (uint32_t)sizeof(payload), true);
        return NULL;
    }
    if (decision == SM_HOTKEY_TAP_SWALLOW) {
        return NULL;
    }
    return event;
}

static void sm_hotkey_tap_stop(void) {
    SmHotkeyTapState *state = g_hotkey_tap;
    if (state == NULL) {
        return;
    }
    g_hotkey_tap = NULL;
    sm_in_tap_thread_stop(&state->base);
    free(state->entries);
    free(state);
}

/* Always takes ownership of `entries` (frees it on every error path and on stop). */
static int32_t sm_hotkey_tap_start(
    uint8_t option_key,
    SmHotkeyTapEntry *entries,
    size_t entry_count
) {
    SmHotkeyTapState *state = (SmHotkeyTapState *)calloc(1, sizeof(SmHotkeyTapState));
    if (state == NULL) {
        free(entries);
        return SM_ERR_FAILED;
    }
    state->option_key = option_key;
    state->entries = entries;
    state->entry_count = entry_count;

    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    int32_t rc = sm_in_tap_thread_start(
        &state->base,
        "spaceman-hotkey-tap",
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        sm_hotkey_tap_callback,
        state,
        NULL,
        NULL
    );
    if (rc != SM_OK) {
        free(entries);
        free(state);
        return rc;
    }
    g_hotkey_tap = state;
    return SM_OK;
}

static EventHandlerRef g_hotkey_handler = NULL;
static EventHotKeyRef *g_hotkey_refs = NULL;
static size_t g_hotkey_count = 0;
static uint64_t g_hotkey_generation = 0;
static uint64_t g_hotkey_next_generation = 1;

static OSStatus sm_hotkey_handler(
    EventHandlerCallRef next_handler,
    EventRef event,
    void *user_data
) {
    (void)next_handler;
    (void)user_data;
    EventHotKeyID hotkey_id = { .signature = 0, .id = 0 };
    OSStatus status = GetEventParameter(
        event,
        kEventParamDirectObject,
        typeEventHotKeyID,
        NULL,
        (ByteCount)sizeof(hotkey_id),
        NULL,
        &hotkey_id
    );
    if (status != noErr || hotkey_id.signature != SM_HOTKEY_SIGNATURE) {
        return SM_EVENT_NOT_HANDLED;
    }
    uint8_t payload[4];
    sm_in_put_u32_le(payload, (uint32_t)hotkey_id.id);
    (void)sm_event_push(SM_EVENT_HOTKEY, 0, payload, (uint32_t)sizeof(payload), true);
    return noErr;
}

static void sm_hotkeys_clear_inner(void) {
    sm_hotkey_tap_stop();
    for (size_t i = 0; i < g_hotkey_count; i++) {
        if (g_hotkey_refs[i] != NULL) {
            (void)UnregisterEventHotKey(g_hotkey_refs[i]);
        }
    }
    free(g_hotkey_refs);
    g_hotkey_refs = NULL;
    g_hotkey_count = 0;
    g_hotkey_generation = 0;
    if (g_hotkey_handler != NULL) {
        (void)RemoveEventHandler(g_hotkey_handler);
        g_hotkey_handler = NULL;
    }
}

int32_t spaceman_mac_hotkeys_replace(
    const SmHotkeySpec *specs,
    uint64_t specs_len,
    uint8_t option_key,
    int32_t *statuses,
    uint64_t statuses_cap,
    uint64_t *out_generation
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (out_generation == NULL) {
        return SM_ERR_INVALID;
    }
    *out_generation = 0;
    if (option_key > SM_OPTION_KEY_RIGHT) {
        return SM_ERR_INVALID;
    }
    if (specs_len > 0 && (specs == NULL || statuses == NULL || statuses_cap < specs_len)) {
        return SM_ERR_INVALID;
    }
    if (specs_len > (uint64_t)UINT32_MAX
        || specs_len > SIZE_MAX / sizeof(EventHotKeyRef)
        || specs_len > SIZE_MAX / sizeof(SmHotkeyTapEntry)) {
        return SM_ERR_INVALID;
    }

    sm_hotkeys_clear_inner();
    if (specs_len == 0) {
        return SM_OK;
    }

    size_t carbon_needed = 0;
    size_t tapped_needed = 0;
    if (option_key == SM_OPTION_KEY_BOTH) {
        carbon_needed = (size_t)specs_len;
    } else {
        for (uint64_t i = 0; i < specs_len; i++) {
            if (sm_in_is_sided_option_chord(specs[i].modifiers)) {
                tapped_needed++;
            } else {
                carbon_needed++;
            }
        }
    }

    EventTargetRef target = NULL;
    EventHandlerRef handler = NULL;
    EventHotKeyRef *refs = NULL;
    if (carbon_needed > 0) {
        target = GetEventDispatcherTarget();
        if (target == NULL) {
            return SM_ERR_UNAVAILABLE;
        }

        EventTypeSpec event_type = {
            .eventClass = SM_EVENT_CLASS_KEYB,
            .eventKind = SM_EVENT_KIND_HOTKEY_PRESSED,
        };
        OSStatus install_status = InstallEventHandler(
            target,
            sm_hotkey_handler,
            1,
            &event_type,
            NULL,
            &handler
        );
        if (install_status != noErr || handler == NULL) {
            return SM_ERR_FAILED;
        }

        refs = (EventHotKeyRef *)calloc(carbon_needed, sizeof(EventHotKeyRef));
        if (refs == NULL) {
            (void)RemoveEventHandler(handler);
            return SM_ERR_FAILED;
        }
    }

    SmHotkeyTapEntry *tapped = NULL;
    if (tapped_needed > 0) {
        tapped = (SmHotkeyTapEntry *)calloc(tapped_needed, sizeof(SmHotkeyTapEntry));
        if (tapped == NULL) {
            free(refs);
            if (handler != NULL) {
                (void)RemoveEventHandler(handler);
            }
            return SM_ERR_FAILED;
        }
    }

    size_t registered = 0;
    size_t carbon_count = 0;
    size_t tapped_count = 0;
    for (uint64_t i = 0; i < specs_len; i++) {
        if (option_key != SM_OPTION_KEY_BOTH && sm_in_is_sided_option_chord(specs[i].modifiers)) {
            tapped[tapped_count++] = (SmHotkeyTapEntry){
                .id = (uint32_t)registered,
                .key_code = specs[i].key_code,
                .modifiers = specs[i].modifiers,
            };
            statuses[i] = 0;
            registered++;
            continue;
        }
        EventHotKeyID hotkey_id = {
            .signature = SM_HOTKEY_SIGNATURE,
            .id = (UInt32)registered,
        };
        EventHotKeyRef ref = NULL;
        OSStatus status = RegisterEventHotKey(
            (UInt32)specs[i].key_code,
            (UInt32)specs[i].modifiers,
            hotkey_id,
            target,
            0,
            &ref
        );
        if (status == noErr && ref != NULL) {
            statuses[i] = 0;
            refs[carbon_count++] = ref;
            registered++;
        } else {
            statuses[i] = (status != noErr) ? (int32_t)status : -1;
        }
    }

    if (registered == 0) {
        free(tapped);
        free(refs);
        if (handler != NULL) {
            (void)RemoveEventHandler(handler);
        }
        return SM_OK;
    }

    if (tapped_count > 0) {
        int32_t tap_rc = sm_hotkey_tap_start(option_key, tapped, tapped_count);
        tapped = NULL;
        if (tap_rc != SM_OK) {
            for (size_t i = 0; i < carbon_count; i++) {
                if (refs[i] != NULL) {
                    (void)UnregisterEventHotKey(refs[i]);
                }
            }
            free(refs);
            if (handler != NULL) {
                (void)RemoveEventHandler(handler);
            }
            return tap_rc;
        }
    } else {
        free(tapped);
    }

    if (carbon_count == 0) {
        free(refs);
        refs = NULL;
        if (handler != NULL) {
            (void)RemoveEventHandler(handler);
            handler = NULL;
        }
    }

    uint64_t generation = g_hotkey_next_generation++;
    if (generation == 0) {
        generation = g_hotkey_next_generation++;
    }
    g_hotkey_handler = handler;
    g_hotkey_refs = refs;
    g_hotkey_count = carbon_count;
    g_hotkey_generation = generation;
    *out_generation = generation;
    return SM_OK;
}

void spaceman_mac_hotkeys_unregister(uint64_t generation) {
    if (!sm_is_main_thread()) {
        return;
    }
    if (generation == 0 || generation != g_hotkey_generation) {
        return;
    }
    sm_hotkeys_clear_inner();
}

void spaceman_mac_hotkeys_clear(void) {
    if (!sm_is_main_thread()) {
        return;
    }
    sm_hotkeys_clear_inner();
}
