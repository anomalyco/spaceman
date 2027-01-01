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
#include "internal.h"
#include "spaceman_mac_test.h"

#include <Carbon/Carbon.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libproc.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Device-dependent Option modifier masks from `<IOKit/hidsystem/IOLLEvent.h>`. */
_Static_assert(NX_DEVICELALTKEYMASK == 0x00000020, "NX_DEVICELALTKEYMASK");
_Static_assert(NX_DEVICERALTKEYMASK == 0x00000040, "NX_DEVICERALTKEYMASK");
#define SM_DEVICE_LALT_MASK ((CGEventFlags)0x00000020ULL)
#define SM_DEVICE_RALT_MASK ((CGEventFlags)0x00000040ULL)

/* Active sided-Option hotkey tap decisions. */
#define SM_HOTKEY_TAP_PASS    0u
#define SM_HOTKEY_TAP_SWALLOW 1u
#define SM_HOTKEY_TAP_FIRE    2u

/* Carbon hotkey signature matching oracle `src/hotkeys.rs` (shared constants in `internal.h`). */
#define SM_HOTKEY_SIGNATURE ((OSType)0x53504D4Eu) /* 'SPMN' */

static inline void sm_put_u32_le(uint8_t out[4], uint32_t v) {
    out[0] = (uint8_t)(v & 0xffu);
    out[1] = (uint8_t)((v >> 8) & 0xffu);
    out[2] = (uint8_t)((v >> 16) & 0xffu);
    out[3] = (uint8_t)((v >> 24) & 0xffu);
}


static uint32_t sm_carbon_modifiers(CGEventFlags flags) {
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

static uint8_t sm_option_side_from_flags(CGEventFlags flags) {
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

static bool sm_option_key_matches(uint8_t option_key, uint8_t side) {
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

static bool sm_is_sided_option_chord(uint32_t carbon_mods) {
    return (carbon_mods & SM_CARBON_OPTION) != 0u
        && (carbon_mods & (SM_CARBON_COMMAND | SM_CARBON_CONTROL)) == 0u;
}

static void sm_push_key_event(
    uint8_t sub,
    uint32_t key_code,
    uint32_t modifiers,
    uint8_t option_side
) {
    uint8_t payload[10];
    payload[0] = sub;
    sm_put_u32_le(payload + 1, key_code);
    sm_put_u32_le(payload + 5, modifiers);
    payload[9] = option_side;
    (void)sm_event_push(SM_EVENT_KEY, 0, payload, (uint32_t)sizeof(payload), false);
}

/* ========================================================================= */
/* 1. Carbon global hotkeys + active sided-Option tap (main thread only)     */
/* ========================================================================= */

typedef struct SmHotkeyTapEntry {
    uint32_t id;
    uint32_t key_code;
    uint32_t modifiers;
} SmHotkeyTapEntry;

/* Shared dedicated-pthread `CFRunLoop` skeleton for `CGEventTap` workers. */
typedef struct SmTapThread {
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    CFMachPortRef tap;
    CFRunLoopSourceRef source;
    CFRunLoopRef run_loop;
    const char *name;
    void (*on_ready)(void);
    void (*on_exit)(void);
    bool ready;
    _Atomic bool stopping;
} SmTapThread;

static void *sm_tap_thread_main(void *arg) {
    SmTapThread *t = (SmTapThread *)arg;
    (void)pthread_setname_np(t->name);

    @autoreleasepool {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRetain(rl);
        CFRunLoopAddSource(rl, t->source, kCFRunLoopCommonModes);
        CGEventTapEnable(t->tap, true);

        /* Signal readiness from inside CFRunLoopRun so CFRunLoopStop can never race entry. */
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
            if (t->on_ready != NULL && !atomic_load_explicit(&t->stopping, memory_order_acquire)) {
                t->on_ready();
            }
            pthread_mutex_lock(&t->lock);
            t->run_loop = rl;
            t->ready = true;
            pthread_cond_broadcast(&t->cond);
            pthread_mutex_unlock(&t->lock);
        });
        CFRunLoopWakeUp(rl);

        CFRunLoopRun();

        if (t->on_exit != NULL) {
            t->on_exit();
        }

        /* Guarantee the spawner never hangs if CFRunLoopRun exited unexpectedly early. */
        pthread_mutex_lock(&t->lock);
        if (!t->ready) {
            t->ready = true;
            pthread_cond_broadcast(&t->cond);
        }
        t->run_loop = NULL;
        pthread_mutex_unlock(&t->lock);

        CGEventTapEnable(t->tap, false);
        CFRunLoopRemoveSource(rl, t->source, kCFRunLoopCommonModes);
        CFMachPortInvalidate(t->tap);
        CFRelease(rl);
    }
    return NULL;
}

static void sm_tap_thread_stop(SmTapThread *t) {
    atomic_store_explicit(&t->stopping, true, memory_order_release);
    if (t->on_exit != NULL) {
        t->on_exit();
    }
    if (t->tap != NULL) {
        CGEventTapEnable(t->tap, false);
    }
    pthread_mutex_lock(&t->lock);
    CFRunLoopRef rl = t->run_loop;
    if (rl != NULL) {
        CFRetain(rl);
    }
    pthread_mutex_unlock(&t->lock);
    if (rl != NULL) {
        CFRunLoopStop(rl);
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
    }

    (void)pthread_join(t->thread, NULL);
    if (t->on_exit != NULL) {
        t->on_exit();
    }
    if (t->source != NULL) {
        CFRelease(t->source);
        t->source = NULL;
    }
    if (t->tap != NULL) {
        CFRelease(t->tap);
        t->tap = NULL;
    }
    pthread_cond_destroy(&t->cond);
    pthread_mutex_destroy(&t->lock);
}

static int32_t sm_tap_thread_start(
    SmTapThread *t,
    const char *name,
    CGEventTapPlacement place,
    CGEventTapOptions options,
    CGEventMask mask,
    CGEventTapCallBack callback,
    void *user_info,
    void (*on_ready)(void),
    void (*on_exit)(void)
) {
    if (pthread_mutex_init(&t->lock, NULL) != 0) {
        return SM_ERR_FAILED;
    }
    if (pthread_cond_init(&t->cond, NULL) != 0) {
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }
    t->tap = NULL;
    t->source = NULL;
    t->run_loop = NULL;
    t->name = name;
    t->on_ready = on_ready;
    t->on_exit = on_exit;
    t->ready = false;
    atomic_init(&t->stopping, false);

    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap, place, options, mask, callback, user_info
    );
    if (tap == NULL) {
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_PERMISSION;
    }

    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }

    t->tap = tap;
    t->source = source;

    if (pthread_create(&t->thread, NULL, sm_tap_thread_main, t) != 0) {
        t->source = NULL;
        t->tap = NULL;
        CFRelease(source);
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        pthread_cond_destroy(&t->cond);
        pthread_mutex_destroy(&t->lock);
        return SM_ERR_FAILED;
    }

    pthread_mutex_lock(&t->lock);
    while (!t->ready) {
        pthread_cond_wait(&t->cond, &t->lock);
    }
    bool running = (t->run_loop != NULL);
    pthread_mutex_unlock(&t->lock);

    if (!running) {
        sm_tap_thread_stop(t);
        return SM_ERR_FAILED;
    }
    return SM_OK;
}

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

static uint8_t sm_hotkey_tap_decide(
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
    uint32_t mods = sm_carbon_modifiers(flags);
    if (!sm_is_sided_option_chord(mods)) {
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
    uint8_t side = sm_option_side_from_flags(flags);
    if (!sm_option_key_matches(option_key, side)) {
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
        sm_push_key_event(sub, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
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
    uint8_t decision = sm_hotkey_tap_decide(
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
        sm_put_u32_le(payload, matched_id);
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
    sm_tap_thread_stop(&state->base);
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
    int32_t rc = sm_tap_thread_start(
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
    sm_put_u32_le(payload, (uint32_t)hotkey_id.id);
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
            if (sm_is_sided_option_chord(specs[i].modifiers)) {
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
        if (option_key != SM_OPTION_KEY_BOTH && sm_is_sided_option_chord(specs[i].modifiers)) {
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

typedef bool (*SmKeyTranslateFn)(
    const void *context,
    uint16_t key_code,
    uint32_t modifier_state,
    uint32_t keyboard_type,
    uint32_t options,
    bool *out_has_scalar,
    uint32_t *out_scalar,
    uint32_t *out_dead_state
);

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

static bool sm_write_key_table_with(
    SmBuf *b,
    SmKeyTranslateFn translate,
    const void *context,
    uint32_t held_state,
    uint32_t keyboard_type
) {
    SmKeyOutput entries[SM_VIRTUAL_KEY_COUNT * 2u];
    uint16_t count = 0;

    for (uint16_t key_code = 0; key_code < SM_VIRTUAL_KEY_COUNT; key_code++) {
        for (uint32_t s = 0; s < 2u; s++) {
            bool shift = (s == 1u);
            uint32_t state = held_state | (shift ? SM_UC_SHIFT_STATE : 0u);
            bool has_scalar = false;
            uint32_t scalar = 0;
            uint32_t ignored_dead = 0;
            if (!translate(
                    context, key_code, state, keyboard_type,
                    (uint32_t)kUCKeyTranslateNoDeadKeysMask,
                    &has_scalar, &scalar, &ignored_dead
                )) {
                return false;
            }
            if (!has_scalar) {
                continue;
            }
            bool ignored_has = false;
            uint32_t ignored_scalar = 0;
            uint32_t dead_state = 0;
            if (!translate(
                    context, key_code, state, keyboard_type,
                    0u,
                    &ignored_has, &ignored_scalar, &dead_state
                )) {
                return false;
            }
            uint8_t flags = 0;
            if (shift) {
                flags |= SM_KEY_FLAG_SHIFT;
            }
            if (dead_state != 0u) {
                flags |= SM_KEY_FLAG_DEAD;
            }
            entries[count++] = (SmKeyOutput){
                .key_code = key_code,
                .flags = flags,
                .scalar = scalar,
            };
        }
    }

    sm_buf_put_u16(b, count);
    for (uint16_t i = 0; i < count; i++) {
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

/* ========================================================================= */
/* 3. Passive key tap (dedicated `spaceman-input-tap` thread, zero AppKit)   */
/* ========================================================================= */

typedef struct SmKeyTapState {
    SmTapThread base;
    uint32_t held;
} SmKeyTapState;

static SmKeyTapState *g_key_tap = NULL;
static _Atomic bool g_tap_flags_active = false;
static _Atomic uint32_t g_tap_held_modifiers = 0u;
static _Atomic uint64_t g_tap_flags_seq = 0ull;

static void sm_tap_flags_publish(bool active, uint32_t modifiers) {
    atomic_store_explicit(&g_tap_held_modifiers, active ? modifiers : 0u, memory_order_relaxed);
    atomic_store_explicit(&g_tap_flags_active, active, memory_order_release);
    (void)atomic_fetch_add_explicit(&g_tap_flags_seq, 1ull, memory_order_release);
}

bool sm_input_tap_held_modifiers(uint32_t *out_modifiers, uint64_t *out_seq) {
    uint64_t seq = atomic_load_explicit(&g_tap_flags_seq, memory_order_acquire);
    bool active = atomic_load_explicit(&g_tap_flags_active, memory_order_acquire);
    uint32_t modifiers = atomic_load_explicit(&g_tap_held_modifiers, memory_order_acquire);
    if (out_modifiers != NULL) {
        *out_modifiers = active ? modifiers : 0u;
    }
    if (out_seq != NULL) {
        *out_seq = seq;
    }
    return active;
}

static void sm_flags_changed(
    uint32_t was,
    uint32_t now,
    bool *out_option_down,
    bool *out_command_up
) {
    *out_option_down = (now & SM_CARBON_OPTION) != 0u && (was & SM_CARBON_OPTION) == 0u;
    *out_command_up = (was & SM_CARBON_COMMAND) != 0u && (now & SM_CARBON_COMMAND) == 0u;
}

static CGEventRef sm_key_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    SmKeyTapState *state = (SmKeyTapState *)user_info;
    if (state == NULL || atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
        return event;
    }
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        sm_tap_flags_publish(false, 0u);
        if (state->base.tap != NULL
            && !atomic_load_explicit(&state->base.stopping, memory_order_acquire)) {
            CGEventTapEnable(state->base.tap, true);
        }
        state->held = 0;
        uint8_t sub = (type == kCGEventTapDisabledByTimeout)
            ? SM_KEY_SUB_TAP_DISABLED_TIMEOUT
            : SM_KEY_SUB_TAP_DISABLED_USER;
        sm_push_key_event(sub, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
        return event;
    }
    if (event == NULL) {
        return event;
    }
    CGEventFlags raw_flags = CGEventGetFlags(event);
    uint32_t modifiers = sm_carbon_modifiers(raw_flags);
    uint8_t option_side = sm_option_side_from_flags(raw_flags);
    if (type == kCGEventFlagsChanged) {
        sm_tap_flags_publish(true, modifiers);
        uint32_t was = state->held;
        state->held = modifiers;
        bool option_down = false;
        bool command_up = false;
        sm_flags_changed(was, modifiers, &option_down, &command_up);
        if (option_down) {
            sm_push_key_event(SM_KEY_SUB_OPTION_DOWN, 0u, modifiers, option_side);
        }
        if (command_up) {
            sm_push_key_event(SM_KEY_SUB_COMMAND_UP, 0u, 0u, (uint8_t)SM_OPTION_SIDE_NONE);
        }
    } else if (type == kCGEventKeyDown
               && (modifiers & SM_CARBON_OPTION) != 0
               && CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) {
        int64_t raw_code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (raw_code >= 0 && raw_code <= (int64_t)UINT32_MAX) {
            sm_push_key_event(SM_KEY_SUB_OPTION_CHORD, (uint32_t)raw_code, modifiers, option_side);
        }
    }
    return event;
}

static void sm_key_tap_on_ready(void) {
    CGEventFlags initial = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState)
        | CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    sm_tap_flags_publish(true, sm_carbon_modifiers(initial));
}

static void sm_key_tap_on_exit(void) {
    sm_tap_flags_publish(false, 0u);
}

static void sm_key_tap_stop(void) {
    SmKeyTapState *state = g_key_tap;
    if (state == NULL) {
        return;
    }
    g_key_tap = NULL;
    sm_tap_thread_stop(&state->base);
    free(state);
}

int32_t spaceman_mac_keys_set_enabled(uint8_t enabled) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (enabled == 0) {
        sm_key_tap_stop();
        return SM_OK;
    }
    if (g_key_tap != NULL) {
        return SM_OK;
    }

    SmKeyTapState *state = (SmKeyTapState *)calloc(1, sizeof(SmKeyTapState));
    if (state == NULL) {
        return SM_ERR_FAILED;
    }

    CGEventMask mask = (1ULL << kCGEventKeyDown) | (1ULL << kCGEventFlagsChanged);
    int32_t rc = sm_tap_thread_start(
        &state->base,
        "spaceman-input-tap",
        kCGTailAppendEventTap,
        kCGEventTapOptionListenOnly,
        mask,
        sm_key_tap_callback,
        state,
        sm_key_tap_on_ready,
        sm_key_tap_on_exit
    );
    if (rc != SM_OK) {
        free(state);
        return rc;
    }
    g_key_tap = state;
    return SM_OK;
}

/* ========================================================================= */
/* 4. Active cross-app Option-click guard + pure parity hook                 */
/* ========================================================================= */

static const char *const kSmSystemChromeOwners[11] = {
    "Dock",
    "Control Center",
    "ControlCenter",
    "SystemUIServer",
    "Notification Center",
    "NotificationCenter",
    "Window Server",
    "WindowServer",
    "Wallpaper",
    "Spotlight",
    "loginwindow",
};

static const char *const kSmSystemChromeBundles[7] = {
    "com.apple.dock",
    "com.apple.controlcenter",
    "com.apple.systemuiserver",
    "com.apple.notificationcenterui",
    "com.apple.Spotlight",
    "com.apple.wallpaper.agent",
    "com.apple.loginwindow",
};

typedef struct SmHitWindow {
    int32_t owner_pid;
    int64_t layer;
    double alpha;
    SmRect frame;
    bool ignores_mouse_events;
    bool has_owner_name;
    const uint8_t *owner_name;
    size_t owner_name_len;
    bool has_bundle_id;
    const uint8_t *bundle_id;
    size_t bundle_id_len;
} SmHitWindow;

static bool sm_rect_contains_i64(SmRect rect, int32_t x, int32_t y) {
    int64_t px = (int64_t)x;
    int64_t py = (int64_t)y;
    int64_t left = (int64_t)rect.x;
    int64_t top = (int64_t)rect.y;
    return px >= left
        && px < left + (int64_t)rect.width
        && py >= top
        && py < top + (int64_t)rect.height;
}

static bool sm_slice_eq_cstr(const uint8_t *bytes, size_t len, const char *lit) {
    size_t lit_len = strlen(lit);
    if (len != lit_len) {
        return false;
    }
    return len == 0 || (bytes != NULL && memcmp(bytes, lit, len) == 0);
}

static bool sm_is_system_chrome(const SmHitWindow *w) {
    if (w->has_owner_name) {
        for (size_t i = 0; i < sizeof(kSmSystemChromeOwners) / sizeof(kSmSystemChromeOwners[0]); i++) {
            if (sm_slice_eq_cstr(w->owner_name, w->owner_name_len, kSmSystemChromeOwners[i])) {
                return true;
            }
        }
    }
    if (w->has_bundle_id) {
        for (size_t i = 0; i < sizeof(kSmSystemChromeBundles) / sizeof(kSmSystemChromeBundles[0]); i++) {
            if (sm_slice_eq_cstr(w->bundle_id, w->bundle_id_len, kSmSystemChromeBundles[i])) {
                return true;
            }
        }
    }
    return false;
}

/* Evaluates one front-to-back window for `OptionClickContext.should_strip_option`.
 * Returns: -1 = keep scanning (continue), 0 = do not strip, 1 = strip Option. */
static int sm_option_click_eval_window(
    const SmHitWindow *w,
    int32_t px,
    int32_t py,
    int32_t frontmost_pid,
    int32_t self_pid
) {
    if (!sm_rect_contains_i64(w->frame, px, py)) {
        return -1;
    }
    if (isnan(w->alpha) || w->alpha <= 0.0) {
        return -1;
    }
    if (w->layer >= SM_LAYER_POPUP_MENU) {
        return 0;
    }
    if (w->owner_pid == self_pid && w->ignores_mouse_events) {
        return -1;
    }
    if (w->layer < 0 || w->layer >= SM_LAYER_DOCK) {
        return 0;
    }
    if (sm_is_system_chrome(w)) {
        return 0;
    }
    return (w->owner_pid > 0 && w->owner_pid != frontmost_pid) ? 1 : 0;
}

/* Payload schema (little-endian, no SMW1 header):
 *   u8 enabled, u8 option_held, u8 option_key (0..2), u8 option_side (0..4),
 *   i32 px, i32 py, u8 has_frontmost, i32 frontmost_pid,
 *   i32 self_pid, u32 strip_count, SmRect strips[strip_count],
 *   u32 win_count, { i32 owner_pid, i64 layer, f64 alpha, SmRect frame,
 *                    u8 ignores_mouse_events, opt_str owner_name, opt_str bundle_id }[]
 * Returns 1 (strip), 0 (keep), or 0xFF on malformed payload. */
SM_TEST_HOOK uint8_t spaceman_mac_test_should_strip_option(const uint8_t *payload, uint64_t payload_len) {
    SmReader r;
    sm_reader_init(&r, payload, (size_t)payload_len);

    uint8_t enabled = 0;
    uint8_t option_held = 0;
    uint8_t option_key = 0;
    uint8_t option_side = 0;
    int32_t px = 0;
    int32_t py = 0;
    uint8_t has_frontmost = 0;
    int32_t frontmost_pid = 0;
    int32_t self_pid = 0;
    uint32_t strip_count = 0;
    if (!sm_read_u8(&r, &enabled)
        || !sm_read_u8(&r, &option_held)
        || !sm_read_u8(&r, &option_key)
        || !sm_read_u8(&r, &option_side)
        || option_key > SM_OPTION_KEY_RIGHT
        || option_side > SM_OPTION_SIDE_UNKNOWN
        || !sm_read_i32(&r, &px)
        || !sm_read_i32(&r, &py)
        || !sm_read_u8(&r, &has_frontmost)
        || !sm_read_i32(&r, &frontmost_pid)
        || !sm_read_i32(&r, &self_pid)
        || !sm_read_u32(&r, &strip_count)) {
        return 0xFFu;
    }
    if (strip_count > sm_reader_remaining(&r) / 16u) {
        return 0xFFu;
    }
    bool in_menu_bar = false;
    for (uint32_t i = 0; i < strip_count; i++) {
        SmRect strip = { 0, 0, 0, 0 };
        if (!sm_read_rect(&r, &strip)) {
            return 0xFFu;
        }
        if (sm_rect_contains_i64(strip, px, py)) {
            in_menu_bar = true;
        }
    }

    uint32_t win_count = 0;
    if (!sm_read_u32(&r, &win_count)) {
        return 0xFFu;
    }
    /* Minimum window record is 4 + 8 + 8 + 16 + 1 + 1 + 1 = 39 bytes. */
    if (win_count > sm_reader_remaining(&r) / 39u) {
        return 0xFFu;
    }

    bool side_ok = (option_key == SM_OPTION_KEY_BOTH)
        || sm_option_key_matches(option_key, option_side);
    int decision = (enabled != 0 && option_held != 0 && side_ok && !in_menu_bar && has_frontmost != 0)
        ? -1
        : 0;
    for (uint32_t i = 0; i < win_count; i++) {
        SmHitWindow w;
        memset(&w, 0, sizeof(w));
        uint8_t ignores = 0;
        uint32_t owner_len = 0;
        uint32_t bundle_len = 0;
        if (!sm_read_i32(&r, &w.owner_pid)
            || !sm_read_i64(&r, &w.layer)
            || !sm_read_f64(&r, &w.alpha)
            || !sm_read_rect(&r, &w.frame)
            || !sm_read_u8(&r, &ignores)
            || !sm_read_opt_str(&r, &w.has_owner_name, &w.owner_name, &owner_len)
            || !sm_read_opt_str(&r, &w.has_bundle_id, &w.bundle_id, &bundle_len)) {
            return 0xFFu;
        }
        w.ignores_mouse_events = (ignores != 0);
        w.owner_name_len = (size_t)owner_len;
        w.bundle_id_len = (size_t)bundle_len;
        if (decision < 0) {
            decision = sm_option_click_eval_window(&w, px, py, frontmost_pid, self_pid);
        }
    }
    if (sm_reader_remaining(&r) != 0) {
        return 0xFFu;
    }
    return (decision == 1) ? 1u : 0u;
}

static bool sm_cf_dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (val == NULL || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return false;
    }
    return CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out);
}

static double sm_cf_dict_alpha(CFDictionaryRef dict) {
    CFTypeRef val = CFDictionaryGetValue(dict, kCGWindowAlpha);
    if (val == NULL || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return 1.0;
    }
    double alpha = 1.0;
    if (!CFNumberGetValue((CFNumberRef)val, kCFNumberDoubleType, &alpha)) {
        return 1.0;
    }
    return alpha;
}

static bool sm_point_in_menu_bar(int32_t px, int32_t py) {
    NSArray<NSValue *> *strips = sm_menu_bar_strips();
    for (NSValue *value in strips) {
        const char *type = value.objCType;
        if (type == NULL) {
            continue;
        }
        SmRect rect = { 0, 0, 0, 0 };
        if (strcmp(type, @encode(SmRect)) == 0) {
            [value getValue:&rect size:sizeof(rect)];
        } else if (strcmp(type, @encode(NSRect)) == 0 || strcmp(type, @encode(CGRect)) == 0) {
            rect = sm_rect_from_cg(value.rectValue);
        } else {
            continue;
        }
        if (sm_rect_contains_i64(rect, px, py)) {
            return true;
        }
    }
    return false;
}

static bool sm_option_click_frontmost_pid(int32_t *out_pid) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (app == nil) {
        return false;
    }
    NSString *bundle = app.bundleIdentifier;
    if (bundle != nil && [bundle isEqualToString:@"com.apple.loginwindow"]) {
        return false;
    }
    pid_t pid = app.processIdentifier;
    if (pid <= 0) {
        return false;
    }
    *out_pid = (int32_t)pid;
    return true;
}

static bool sm_own_window_is_interactive(uint32_t window_id, NSArray<NSWindow *> *windows) {
    for (NSWindow *window in windows) {
        if (window.isVisible && !window.ignoresMouseEvents) {
            NSInteger num = window.windowNumber;
            if (num >= 0 && (uint64_t)num == (uint64_t)window_id) {
                return true;
            }
        }
    }
    return false;
}

static bool sm_option_click_should_strip_live(int32_t px, int32_t py, int32_t self_pid) {
    if (sm_point_in_menu_bar(px, py)) {
        return false;
    }
    int32_t frontmost_pid = 0;
    if (!sm_option_click_frontmost_pid(&frontmost_pid)) {
        return false;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (list == NULL) {
        return false;
    }

    NSArray<NSWindow *> *own_windows = nil;
    bool loaded_own = false;
    int decision = -1;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count && decision < 0; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(list, i);
        if (item == NULL || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFDictionaryRef dict = (CFDictionaryRef)item;
        CFTypeRef bounds_raw = CFDictionaryGetValue(dict, kCGWindowBounds);
        if (bounds_raw == NULL || CFGetTypeID(bounds_raw) != CFDictionaryGetTypeID()) {
            continue;
        }
        CGRect cg_frame = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)bounds_raw, &cg_frame)) {
            continue;
        }
        SmRect frame = sm_rect_from_cg(cg_frame);
        if (!sm_rect_contains_i64(frame, px, py)) {
            continue;
        }
        double alpha = sm_cf_dict_alpha(dict);
        if (isnan(alpha) || alpha <= 0.0) {
            continue;
        }
        int64_t layer = 0;
        int64_t raw_id = 0;
        int64_t raw_pid = 0;
        if (!sm_cf_dict_i64(dict, kCGWindowLayer, &layer)
            || !sm_cf_dict_i64(dict, kCGWindowNumber, &raw_id)
            || !sm_cf_dict_i64(dict, kCGWindowOwnerPID, &raw_pid)) {
            continue;
        }
        if (raw_id < 0 || raw_id > (int64_t)UINT32_MAX
            || raw_pid < (int64_t)INT32_MIN || raw_pid > (int64_t)INT32_MAX) {
            continue;
        }
        int32_t owner_pid = (int32_t)raw_pid;
        uint32_t window_id = (uint32_t)raw_id;

        bool ignores_mouse = false;
        if (owner_pid == self_pid) {
            if (!loaded_own) {
                own_windows = NSApplication.sharedApplication.windows;
                loaded_own = true;
            }
            ignores_mouse = !sm_own_window_is_interactive(window_id, own_windows);
        }

        const char *owner_cstr = NULL;
        CFTypeRef owner_raw = CFDictionaryGetValue(dict, kCGWindowOwnerName);
        if (owner_raw != NULL && CFGetTypeID(owner_raw) == CFStringGetTypeID()) {
            owner_cstr = ((__bridge NSString *)owner_raw).UTF8String;
        }

        const char *bundle_cstr = NULL;
        if (owner_pid > 0 && owner_pid != self_pid && layer >= 0 && layer < SM_LAYER_DOCK) {
            NSRunningApplication *owner_app =
                [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)owner_pid];
            NSString *bundle_id = owner_app.bundleIdentifier;
            if (bundle_id != nil) {
                bundle_cstr = bundle_id.UTF8String;
            }
        }

        SmHitWindow w = {
            .owner_pid = owner_pid,
            .layer = layer,
            .alpha = alpha,
            .frame = frame,
            .ignores_mouse_events = ignores_mouse,
            .has_owner_name = (owner_cstr != NULL),
            .owner_name = (const uint8_t *)owner_cstr,
            .owner_name_len = (owner_cstr != NULL) ? strlen(owner_cstr) : 0,
            .has_bundle_id = (bundle_cstr != NULL),
            .bundle_id = (const uint8_t *)bundle_cstr,
            .bundle_id_len = (bundle_cstr != NULL) ? strlen(bundle_cstr) : 0,
        };
        decision = sm_option_click_eval_window(&w, px, py, frontmost_pid, self_pid);
    }

    CFRelease(list);
    return decision == 1;
}

static CFMachPortRef g_option_click_tap = NULL;
static CFRunLoopSourceRef g_option_click_source = NULL;
static int32_t g_option_click_self_pid = 0;
static _Atomic uint8_t g_option_click_key = (uint8_t)SM_OPTION_KEY_BOTH;

static CGEventFlags sm_strip_option_flag(CGEventFlags flags) {
    return flags & ~(kCGEventFlagMaskAlternate | SM_DEVICE_LALT_MASK | SM_DEVICE_RALT_MASK);
}

static CGEventRef sm_option_click_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *user_info
) {
    (void)proxy;
    (void)user_info;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_option_click_tap != NULL) {
            CGEventTapEnable(g_option_click_tap, true);
        }
        return event;
    }
    if (type != kCGEventLeftMouseDown || event == NULL) {
        return event;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    if ((flags & kCGEventFlagMaskAlternate) == 0) {
        return event;
    }
    uint8_t option_key = atomic_load_explicit(&g_option_click_key, memory_order_acquire);
    if (!sm_option_key_matches(option_key, sm_option_side_from_flags(flags))) {
        return event;
    }
    @autoreleasepool {
        CGPoint raw = CGEventGetLocation(event);
        int32_t px = sm_round_i32(raw.x);
        int32_t py = sm_round_i32(raw.y);
        if (sm_option_click_should_strip_live(px, py, g_option_click_self_pid)) {
            CGEventSetFlags(event, sm_strip_option_flag(flags));
        }
    }
    return event;
}

static void sm_option_click_stop(void) {
    if (g_option_click_tap != NULL) {
        CGEventTapEnable(g_option_click_tap, false);
    }
    if (g_option_click_source != NULL) {
        CFRunLoopRef main_rl = CFRunLoopGetMain();
        if (main_rl != NULL) {
            CFRunLoopRemoveSource(main_rl, g_option_click_source, kCFRunLoopCommonModes);
        }
        CFRelease(g_option_click_source);
        g_option_click_source = NULL;
    }
    if (g_option_click_tap != NULL) {
        CFMachPortInvalidate(g_option_click_tap);
        CFRelease(g_option_click_tap);
        g_option_click_tap = NULL;
    }
}

int32_t spaceman_mac_option_click_set_enabled(uint8_t enabled, uint8_t option_key) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (option_key > SM_OPTION_KEY_RIGHT) {
        return SM_ERR_INVALID;
    }
    atomic_store_explicit(&g_option_click_key, option_key, memory_order_release);
    if (enabled == 0) {
        sm_option_click_stop();
        return SM_OK;
    }
    if (g_option_click_tap != NULL) {
        return SM_OK;
    }

    CFRunLoopRef main_rl = CFRunLoopGetMain();
    if (main_rl == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    g_option_click_self_pid = (int32_t)getpid();

    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        1ULL << kCGEventLeftMouseDown,
        sm_option_click_callback,
        NULL
    );
    if (tap == NULL) {
        return SM_ERR_PERMISSION;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return SM_ERR_FAILED;
    }

    g_option_click_tap = tap;
    g_option_click_source = source;
    CFRunLoopAddSource(main_rl, source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    return SM_OK;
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
        if (!sm_cf_dict_i64(user, CFSTR("kCGSSessionSecureInputPID"), &pid)) {
            continue;
        }
        int64_t owner_uid = 0;
        if (sm_cf_dict_i64(user, CFSTR("kCGSSessionUserIDKey"), &owner_uid)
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
        *out_val = (uint64_t)sm_carbon_modifiers((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 1u) {
        bool option_down = false;
        bool command_up = false;
        uint32_t now = (uint32_t)b;
        sm_flags_changed((uint32_t)a, now, &option_down, &command_up);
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
        *out_val = (uint64_t)sm_strip_option_flag((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 4u) {
        *out_val = (uint64_t)sm_option_side_from_flags((CGEventFlags)a);
        return SM_OK;
    }
    if (mode == 5u) {
        if (a > (uint64_t)UINT8_MAX || b > (uint64_t)UINT8_MAX) {
            return SM_ERR_INVALID;
        }
        *out_val = sm_option_key_matches((uint8_t)a, (uint8_t)b) ? 1ull : 0ull;
        return SM_OK;
    }
    if (mode == 6u) {
        if (a > (uint64_t)UINT32_MAX) {
            return SM_ERR_INVALID;
        }
        *out_val = sm_is_sided_option_chord((uint32_t)a) ? 1ull : 0ull;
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
            uint8_t decision = sm_hotkey_tap_decide(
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
            sm_put_u32_le(out + off + 1u, matched_id);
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
