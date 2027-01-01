/* Shared private declarations for `command_tab.m` and `command_tab/`.
 *
 * See `command_tab.m` for symbolic-hotkey guard safety invariants and privacy
 * invariants (zero window titles or `AXDocument` values).
 */
#pragma once

#include "internal.h"

#include <Carbon/Carbon.h>
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ------------------------------------------------------------------------- */
/* Internal constants (shared Carbon/TIS/FNV-1a/symbolic in `internal.h`)    */
/* ------------------------------------------------------------------------- */

#define SM_CT_HOTKEY_SIGNATURE    ((OSType)0x53504354u) /* 'SPCT' */
#define SM_CT_KEY_TAB             48u
#define SM_CT_HOTKEY_ID_FORWARD   0u
#define SM_CT_HOTKEY_ID_BACKWARD  1u

#define SM_CT_KEY_NONE            ((uint16_t)0xFFFFu)
#define SM_CT_LETTER_COUNT        9u
#define SM_CT_ANSI_GRAVE          ((uint16_t)0x32u)

#define SM_CT_MARKER_SUFFIX_ROOM  40u
_Static_assert(PATH_MAX > SM_CT_MARKER_SUFFIX_ROOM, "PATH_MAX > SM_CT_MARKER_SUFFIX_ROOM");
#define SM_CT_MARKER_MAX_BYTES    512u
#define SM_CT_READY_TIMEOUT_MS    2000
#define SM_CT_REAP_TIMEOUT_MS     500
#define SM_CT_REAP_RESTORE_MS     1000
#define SM_CT_REAP_KILL_MS        200u
#define SM_CT_DEFERRED_REAP_CAP   16u
#define SM_CT_LOCK_TIMEOUT_MS     1000u
#define SM_CT_RESTORE_ATTEMPTS    4u
#define SM_CT_WATCHDOG_FLAG       "--symbolic-hotkey-watchdog"

typedef struct SmCtLetterKeys {
    uint16_t grave;
    uint16_t this_desk;
    uint16_t float_key;
    uint16_t left;
    uint16_t down;
    uint16_t up;
    uint16_t right;
    uint16_t bring;
    uint16_t quit;
} SmCtLetterKeys;

typedef struct SmCtTapState {
    CFMachPortRef tap;
    CFRunLoopSourceRef source;
    SmCtLetterKeys letters;
    bool has_fingerprint;
    uint64_t fingerprint_hash;
    uint64_t primary_hash;
    uint64_t ascii_hash;
    _Atomic bool enabled;
    bool command_held;
} SmCtTapState;

/* Low-level POSIX I/O, path validation, and `command-tab.json` marker (`command_tab/marker.m`). */
__attribute__((visibility("hidden")))
extern bool sm_ct_copy_file_path(
    const uint8_t *path,
    uint64_t path_len,
    char out[PATH_MAX]
);
__attribute__((visibility("hidden")))
extern bool sm_ct_write_all(int fd, const void *data, size_t len);
__attribute__((visibility("hidden")))
extern void sm_ct_close_fd(int *fd);
__attribute__((visibility("hidden")))
extern bool sm_ct_open_pipe_cloexec(int fds[2]);
__attribute__((visibility("hidden")))
extern uint64_t sm_ct_monotonic_ms(void);
__attribute__((visibility("hidden")))
extern void sm_ct_sleep_ms(uint32_t ms);
__attribute__((visibility("hidden")))
extern bool sm_ct_write_marker_atomic(
    const char *marker_path,
    uint32_t agent_pid,
    uint32_t watchdog_pid
);
__attribute__((visibility("hidden")))
extern bool sm_ct_read_marker(
    const char *marker_path,
    uint32_t *out_agent_pid,
    uint32_t *out_watchdog_pid
);
__attribute__((visibility("hidden")))
extern int sm_ct_lock_marker(const char *marker_path, bool create_parents);
__attribute__((visibility("hidden")))
extern void sm_ct_unlock_marker(int *lock_fd);
__attribute__((visibility("hidden")))
extern void sm_ct_remove_marker_of(
    const char *marker_path,
    uint32_t expected_agent_pid,
    uint32_t expected_watchdog_pid
);

/* Symbolic hotkey restore and event emission (`command_tab.m`). */
__attribute__((visibility("hidden")))
extern int32_t sm_ct_restore_symbolic_hotkeys_once(
    uint32_t *out_hotkey,
    int32_t *out_cg_status
);
__attribute__((visibility("hidden")))
extern void sm_ct_push_event(uint8_t sub, uint8_t arg);

/* Watchdog spawn and bounded reaper (`command_tab/watchdog.m`). */
__attribute__((visibility("hidden")))
extern void sm_ct_drain_deferred_reaps(void);
__attribute__((visibility("hidden")))
extern void sm_ct_reap_watchdog(pid_t pid, uint32_t timeout_ms);
__attribute__((visibility("hidden")))
extern bool sm_ct_spawn_watchdog(
    const char *marker_path,
    pid_t *out_pid,
    int *out_ctrl_write_fd
);

/* Scoped HID `CGEventTap` state and lifecycle (`command_tab/tap.m`). */
__attribute__((visibility("hidden")))
extern SmCtTapState sm_ct_tap;
__attribute__((visibility("hidden")))
extern void sm_ct_refresh_letters(void);
__attribute__((visibility("hidden")))
extern void sm_ct_tap_destroy(void);
__attribute__((visibility("hidden")))
extern bool sm_ct_tap_create_disabled(void);
