/* Shared private declarations for `input.m` and `input/`.
 *
 * Privacy invariant: never reads typed characters, never logs window titles or
 * `AXDocument` values, and never places them in any payload.
 */
#pragma once

#include "internal.h"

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

static inline void sm_in_put_u32_le(uint8_t out[4], uint32_t v) {
    out[0] = (uint8_t)(v & 0xffu);
    out[1] = (uint8_t)((v >> 8) & 0xffu);
    out[2] = (uint8_t)((v >> 16) & 0xffu);
    out[3] = (uint8_t)((v >> 24) & 0xffu);
}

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

/* Shared modifier and key-event helpers (`input.m`). */
__attribute__((visibility("hidden")))
extern uint32_t sm_in_carbon_modifiers(CGEventFlags flags);
__attribute__((visibility("hidden")))
extern uint8_t sm_in_option_side_from_flags(CGEventFlags flags);
__attribute__((visibility("hidden")))
extern bool sm_in_option_key_matches(uint8_t option_key, uint8_t side);
static inline bool sm_in_is_sided_option_chord(uint32_t carbon_mods) {
    return (carbon_mods & SM_CARBON_OPTION) != 0u
        && (carbon_mods & (SM_CARBON_COMMAND | SM_CARBON_CONTROL)) == 0u;
}
__attribute__((visibility("hidden")))
extern void sm_in_push_key_event(
    uint8_t sub,
    uint32_t key_code,
    uint32_t modifiers,
    uint8_t option_side
);

/* Dedicated-pthread `CGEventTap` worker and tap helpers (`input/taps.m`). */
__attribute__((visibility("hidden")))
extern void sm_in_tap_thread_stop(SmTapThread *t);
__attribute__((visibility("hidden")))
extern int32_t sm_in_tap_thread_start(
    SmTapThread *t,
    const char *name,
    CGEventTapPlacement place,
    CGEventTapOptions options,
    CGEventMask mask,
    CGEventTapCallBack callback,
    void *user_info,
    void (*on_ready)(void),
    void (*on_exit)(void)
);
__attribute__((visibility("hidden")))
extern void sm_in_flags_changed(
    uint32_t was,
    uint32_t now,
    bool *out_option_down,
    bool *out_command_up
);
__attribute__((visibility("hidden")))
extern bool sm_in_cf_dict_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out);
__attribute__((visibility("hidden")))
extern CGEventFlags sm_in_strip_option_flag(CGEventFlags flags);

/* Active sided-Option hotkey tap decision (`input/hotkeys.m`). */
__attribute__((visibility("hidden")))
extern uint8_t sm_in_hotkey_tap_decide(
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
);
