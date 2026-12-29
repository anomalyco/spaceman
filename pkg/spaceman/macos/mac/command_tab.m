/* Symbolic-hotkey guard, `--symbolic-hotkey-watchdog` process, independent
 * `'SPCT'` Carbon Command-Tab / Command-Shift-Tab handler, scoped HID
 * `CGEventTap`, and switcher app quit/hide helpers.
 *
 * Ports oracle `src/input_supervisor/symbolic_guard.rs`,
 * `src/macos/symbolic_hotkeys.rs` (guard + watchdog half; read-only status and
 * restore live in `input.m`), `src/hotkeys/command_tab.rs`, and
 * `src/macos/switcher_tap.rs`.
 *
 * Safety invariants:
 *   - Never disables Dock symbolic hotkeys 1 and 2 when they are already off
 *     (for example, owned by AltTab) unless this process already holds the
 *     marker; never spawns a watchdog or re-enables them on release in that
 *     case.
 *   - Always spawns the watchdog in its own process group (`pgid = 0`) with
 *     `POSIX_SPAWN_CLOEXEC_DEFAULT`, waits (bounded) for `"ready\n"`, writes
 *     mode-`0600` `command-tab.json` atomically, and writes `"ACTIVATE\n"`
 *     BEFORE disabling symbolic hotkeys 1 and 2.
 *   - Registers `'SPCT'` Carbon hotkeys ONLY after symbolic hotkeys are
 *     disabled, and rolls back immediately if registration fails.
 *   - Creates the scoped HID `CGEventTap` disabled and enables it ONLY while
 *     the switcher is open. Never reads typed characters from events; resolves
 *     virtual key codes against the active keyboard layout on open.
 *   - On clean disarm: disables/destroys tap, unregisters `'SPCT'`, restores
 *     symbolic hotkeys FIRST, removes only its own `command-tab.json`, sends
 *     `"DISARM\n"`, closes the pipe, and reaps the watchdog (bounded).
 *   - Log wording: never emits `panic`, `error`, or `fatal` in `sm_log` lines.
 *
 * Privacy invariant: zero window titles or `AXDocument` values ever appear in
 * any event, marker, or log line here.
 */
#include "internal.h"
#include "spaceman_mac_test.h"

#include <Carbon/Carbon.h>
#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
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
/* Public ABI constants (guarded until mirrored in `spaceman_mac.h`)         */
/* ------------------------------------------------------------------------- */

#ifndef SM_EVENT_COMMAND_TAB
#define SM_EVENT_COMMAND_TAB 11u
#endif

#ifndef SM_COMMAND_TAB_ARMED
#define SM_COMMAND_TAB_ARMED 0
#endif
#ifndef SM_COMMAND_TAB_ALREADY_DISABLED
#define SM_COMMAND_TAB_ALREADY_DISABLED 1
#endif

#ifndef SM_COMMAND_TAB_SUB_FORWARD
#define SM_COMMAND_TAB_SUB_FORWARD      1u
#define SM_COMMAND_TAB_SUB_BACKWARD     2u
#define SM_COMMAND_TAB_SUB_KEY          3u
#define SM_COMMAND_TAB_SUB_WORKSPACE    4u
#define SM_COMMAND_TAB_SUB_COMMAND_UP   5u
#define SM_COMMAND_TAB_SUB_TAP_DISABLED 6u
#endif

#ifndef SM_SWITCHER_KEY_TAB_FORWARD
#define SM_SWITCHER_KEY_TAB_FORWARD    1u
#define SM_SWITCHER_KEY_TAB_BACKWARD   2u
#define SM_SWITCHER_KEY_ESCAPE         3u
#define SM_SWITCHER_KEY_GRAVE_FORWARD  4u
#define SM_SWITCHER_KEY_GRAVE_BACKWARD 5u
#define SM_SWITCHER_KEY_THIS_DESK      6u
#define SM_SWITCHER_KEY_FLOAT          7u
#define SM_SWITCHER_KEY_LEFT           8u
#define SM_SWITCHER_KEY_RIGHT          9u
#define SM_SWITCHER_KEY_UP             10u
#define SM_SWITCHER_KEY_DOWN           11u
#define SM_SWITCHER_KEY_BRING          12u
#define SM_SWITCHER_KEY_QUIT           13u
#define SM_SWITCHER_KEY_HIDE           14u
#endif

#ifndef SM_COMMAND_TAB_DISABLE_TIMEOUT
#define SM_COMMAND_TAB_DISABLE_TIMEOUT 0u
#define SM_COMMAND_TAB_DISABLE_USER    1u
#endif

/* ------------------------------------------------------------------------- */
/* Internal constants                                                        */
/* ------------------------------------------------------------------------- */

#define SM_CT_SYMBOLIC_FORWARD    1u
#define SM_CT_SYMBOLIC_BACKWARD   2u

#define SM_CT_HOTKEY_SIGNATURE    ((OSType)0x53504354u) /* 'SPCT' */
#define SM_CT_EVENT_CLASS_KEYB    ((OSType)0x6B657962u) /* 'keyb' */
#define SM_CT_EVENT_KIND_PRESSED  5u
#define SM_CT_EVENT_NOT_HANDLED   ((OSStatus)(-9874))
#define SM_CT_KEY_TAB             48u
#define SM_CT_CARBON_COMMAND      (1u << 8)
#define SM_CT_CARBON_SHIFT        (1u << 9)
#define SM_CT_HOTKEY_ID_FORWARD   0u
#define SM_CT_HOTKEY_ID_BACKWARD  1u

#define SM_CT_KEY_NONE            ((uint16_t)0xFFFFu)
#define SM_CT_LETTER_COUNT        9u
#define SM_CT_VIRTUAL_KEY_COUNT   128u
#define SM_CT_UC_SHIFT_STATE      2u
#define SM_CT_FNV1A_OFFSET        0xcbf29ce484222325ull
#define SM_CT_FNV1A_PRIME         0x00000100000001b3ull
#define SM_CT_ANSI_GRAVE          ((uint16_t)0x32u)

#define SM_CT_MARKER_SUFFIX_ROOM  40u
#define SM_CT_MARKER_MAX_BYTES    512u
#define SM_CT_READY_TIMEOUT_MS    2000
#define SM_CT_REAP_TIMEOUT_MS     500
#define SM_CT_REAP_RESTORE_MS     1000
#define SM_CT_REAP_KILL_MS        200u
#define SM_CT_DEFERRED_REAP_CAP   16u
#define SM_CT_LOCK_TIMEOUT_MS     1000u
#define SM_CT_RESTORE_ATTEMPTS    4u
#define SM_CT_WATCHDOG_FLAG       "--symbolic-hotkey-watchdog"

/* ========================================================================= */
/* 1. Low-level POSIX I/O, path validation, and `command-tab.json` marker    */
/* ========================================================================= */

static bool sm_ct_valid_utf8(const uint8_t *bytes, size_t len) {
    size_t i = 0;
    while (i < len) {
        uint8_t b0 = bytes[i];
        if (b0 < 0x80u) {
            i += 1;
        } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
            if (i + 1 >= len || (bytes[i + 1] & 0xC0u) != 0x80u) {
                return false;
            }
            i += 2;
        } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
            if (i + 2 >= len) {
                return false;
            }
            uint8_t b1 = bytes[i + 1];
            uint8_t b2 = bytes[i + 2];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) {
                return false;
            }
            if ((b0 == 0xE0u && b1 < 0xA0u) || (b0 == 0xEDu && b1 >= 0xA0u)) {
                return false;
            }
            i += 3;
        } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
            if (i + 3 >= len) {
                return false;
            }
            uint8_t b1 = bytes[i + 1];
            uint8_t b2 = bytes[i + 2];
            uint8_t b3 = bytes[i + 3];
            if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) {
                return false;
            }
            if ((b0 == 0xF0u && b1 < 0x90u) || (b0 == 0xF4u && b1 >= 0x90u)) {
                return false;
            }
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

/* Copies and validates an absolute UTF-8 file path into `out` (size `PATH_MAX`).
 * Leaves `SM_CT_MARKER_SUFFIX_ROOM` bytes so atomic temp siblings always fit. */
static bool sm_ct_copy_file_path(
    const uint8_t *path,
    uint64_t path_len,
    char out[PATH_MAX]
) {
    if (path == NULL || path_len == 0u || path_len + SM_CT_MARKER_SUFFIX_ROOM >= (uint64_t)PATH_MAX) {
        return false;
    }
    if (path[0] != (uint8_t)'/' || path[path_len - 1u] == (uint8_t)'/') {
        return false;
    }
    if (memchr(path, '\0', (size_t)path_len) != NULL) {
        return false;
    }
    if (!sm_ct_valid_utf8(path, (size_t)path_len)) {
        return false;
    }
    memcpy(out, path, (size_t)path_len);
    out[path_len] = '\0';
    return true;
}

static bool sm_ct_write_all(int fd, const void *data, size_t len) {
    const uint8_t *ptr = (const uint8_t *)data;
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, ptr + written, len - written);
        if (n > 0) {
            written += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

static void sm_ct_close_fd(int *fd) {
    if (fd != NULL && *fd >= 0) {
        int value = *fd;
        *fd = -1;
        while (close(value) < 0 && errno == EINTR) {
            /* retry */
        }
    }
}

static bool sm_ct_set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) {
        return false;
    }
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0;
}

static bool sm_ct_open_pipe_cloexec(int fds[2]) {
    fds[0] = -1;
    fds[1] = -1;
    if (pipe(fds) != 0) {
        return false;
    }
    if (!sm_ct_set_cloexec(fds[0]) || !sm_ct_set_cloexec(fds[1])) {
        sm_ct_close_fd(&fds[0]);
        sm_ct_close_fd(&fds[1]);
        return false;
    }
#ifdef F_SETNOSIGPIPE
    (void)fcntl(fds[1], F_SETNOSIGPIPE, 1);
#endif
    return true;
}

static uint64_t sm_ct_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

static void sm_ct_sleep_ms(uint32_t ms) {
    struct timespec req = {
        .tv_sec = (time_t)(ms / 1000u),
        .tv_nsec = (long)((ms % 1000u) * 1000000u),
    };
    while (nanosleep(&req, &req) < 0 && errno == EINTR) {
        /* retry */
    }
}

static bool sm_ct_mkdir_parents(const char *file_path) {
    char dir[PATH_MAX];
    size_t len = strlen(file_path);
    if (len == 0u || len >= sizeof(dir)) {
        return false;
    }
    memcpy(dir, file_path, len + 1u);
    char *slash = strrchr(dir, '/');
    if (slash == NULL) {
        return false;
    }
    if (slash == dir) {
        return true; /* root directory */
    }
    *slash = '\0';
    for (char *p = dir + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(dir, 0700) != 0 && errno != EEXIST) {
                return false;
            }
            *p = '/';
        }
    }
    if (mkdir(dir, 0700) != 0 && errno != EEXIST) {
        return false;
    }
    struct stat st;
    return stat(dir, &st) == 0 && S_ISDIR(st.st_mode);
}

static bool sm_ct_write_marker_atomic(
    const char *marker_path,
    uint32_t agent_pid,
    uint32_t watchdog_pid
) {
    if (!sm_ct_mkdir_parents(marker_path)) {
        return false;
    }
    char tmp_path[PATH_MAX];
    int tlen = snprintf(
        tmp_path,
        sizeof(tmp_path),
        "%s.tmp.%u.XXXXXX",
        marker_path,
        (unsigned int)getpid()
    );
    if (tlen <= 0 || (size_t)tlen >= sizeof(tmp_path)) {
        return false;
    }
    int fd = mkstemp(tmp_path);
    if (fd < 0) {
        return false;
    }
    (void)sm_ct_set_cloexec(fd);
    if (fchmod(fd, 0600) != 0) {
        sm_ct_close_fd(&fd);
        (void)unlink(tmp_path);
        return false;
    }
    char body[96];
    int blen = snprintf(
        body,
        sizeof(body),
        "{\"agent_pid\":%u,\"watchdog_pid\":%u}",
        (unsigned int)agent_pid,
        (unsigned int)watchdog_pid
    );
    if (blen <= 0 || (size_t)blen >= sizeof(body)) {
        sm_ct_close_fd(&fd);
        (void)unlink(tmp_path);
        return false;
    }
    bool ok = sm_ct_write_all(fd, body, (size_t)blen) && fsync(fd) == 0;
    sm_ct_close_fd(&fd);
    if (!ok) {
        (void)unlink(tmp_path);
        return false;
    }
    if (rename(tmp_path, marker_path) != 0) {
        (void)unlink(tmp_path);
        return false;
    }
    return true;
}

static void sm_ct_skip_ws(const uint8_t *data, size_t len, size_t *pos) {
    while (*pos < len) {
        uint8_t c = data[*pos];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            *pos += 1u;
        } else {
            break;
        }
    }
}

static bool sm_ct_match_lit(const uint8_t *data, size_t len, size_t *pos, const char *lit, size_t lit_len) {
    if (len - *pos < lit_len || memcmp(data + *pos, lit, lit_len) != 0) {
        return false;
    }
    *pos += lit_len;
    return true;
}

static bool sm_ct_parse_u32(const uint8_t *data, size_t len, size_t *pos, uint32_t *out) {
    if (*pos >= len || data[*pos] < '0' || data[*pos] > '9') {
        return false;
    }
    if (data[*pos] == '0') {
        *pos += 1u;
        if (*pos < len && data[*pos] >= '0' && data[*pos] <= '9') {
            return false; /* no leading zeros in JSON numbers */
        }
        *out = 0u;
        return true;
    }
    uint64_t value = 0u;
    while (*pos < len && data[*pos] >= '0' && data[*pos] <= '9') {
        value = value * 10ull + (uint64_t)(data[*pos] - '0');
        if (value > (uint64_t)UINT32_MAX) {
            return false;
        }
        *pos += 1u;
    }
    *out = (uint32_t)value;
    return true;
}

/* Strictly parses `{"agent_pid":<u32>,"watchdog_pid":<u32>}` (either key order,
 * optional JSON whitespace, no duplicate/extra keys, no trailing bytes).
 * Allocation-free and async-signal-safe so the watchdog can call it directly. */
static bool sm_ct_parse_marker_json(
    const uint8_t *data,
    size_t len,
    uint32_t *out_agent_pid,
    uint32_t *out_watchdog_pid
) {
    if (data == NULL || len == 0u || len > SM_CT_MARKER_MAX_BYTES) {
        return false;
    }
    size_t pos = 0u;
    sm_ct_skip_ws(data, len, &pos);
    if (pos >= len || data[pos] != '{') {
        return false;
    }
    pos += 1u;

    bool has_agent = false;
    bool has_watchdog = false;
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;

    for (int field = 0; field < 2; field++) {
        sm_ct_skip_ws(data, len, &pos);
        if (field > 0) {
            if (pos >= len || data[pos] != ',') {
                return false;
            }
            pos += 1u;
            sm_ct_skip_ws(data, len, &pos);
        }
        bool is_agent = false;
        if (sm_ct_match_lit(data, len, &pos, "\"agent_pid\"", 11u)) {
            if (has_agent) {
                return false;
            }
            is_agent = true;
        } else if (sm_ct_match_lit(data, len, &pos, "\"watchdog_pid\"", 14u)) {
            if (has_watchdog) {
                return false;
            }
            is_agent = false;
        } else {
            return false;
        }
        sm_ct_skip_ws(data, len, &pos);
        if (pos >= len || data[pos] != ':') {
            return false;
        }
        pos += 1u;
        sm_ct_skip_ws(data, len, &pos);
        uint32_t value = 0u;
        if (!sm_ct_parse_u32(data, len, &pos, &value)) {
            return false;
        }
        if (is_agent) {
            has_agent = true;
            agent_pid = value;
        } else {
            has_watchdog = true;
            watchdog_pid = value;
        }
    }

    sm_ct_skip_ws(data, len, &pos);
    if (pos >= len || data[pos] != '}') {
        return false;
    }
    pos += 1u;
    sm_ct_skip_ws(data, len, &pos);
    if (pos != len || !has_agent || !has_watchdog) {
        return false;
    }
    if (out_agent_pid != NULL) {
        *out_agent_pid = agent_pid;
    }
    if (out_watchdog_pid != NULL) {
        *out_watchdog_pid = watchdog_pid;
    }
    return true;
}

/* Allocation-free, async-signal-safe marker read. */
static bool sm_ct_read_marker(
    const char *marker_path,
    uint32_t *out_agent_pid,
    uint32_t *out_watchdog_pid
) {
    int fd = -1;
    do {
        fd = open(marker_path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        return false;
    }
    uint8_t buf[SM_CT_MARKER_MAX_BYTES + 1u];
    size_t total = 0u;
    while (total < sizeof(buf)) {
        ssize_t n = read(fd, buf + total, sizeof(buf) - total);
        if (n > 0) {
            total += (size_t)n;
        } else if (n == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else {
            sm_ct_close_fd(&fd);
            return false;
        }
    }
    sm_ct_close_fd(&fd);
    if (total > SM_CT_MARKER_MAX_BYTES) {
        return false;
    }
    return sm_ct_parse_marker_json(buf, total, out_agent_pid, out_watchdog_pid);
}

/* Builds `<marker_path>.lock` without `snprintf` so the dry-run forked watchdog
 * stays strictly async-signal-safe. */
static bool sm_ct_build_lock_path(const char *marker_path, char out[PATH_MAX]) {
    if (marker_path == NULL || marker_path[0] == '\0') {
        return false;
    }
    static const char kSuffix[] = ".lock";
    const size_t suffix_len = sizeof(kSuffix) - 1u;
    size_t len = strlen(marker_path);
    if (len + suffix_len >= PATH_MAX) {
        return false;
    }
    memcpy(out, marker_path, len);
    memcpy(out + len, kSuffix, suffix_len + 1u);
    return true;
}

/* Acquires an exclusive advisory `flock` on the mode-`0600` sibling lockfile
 * `<marker_path>.lock` with a bounded non-blocking retry. Never unlink the
 * lockfile in production (that would split mutual exclusion across inodes), and
 * never hold it across `poll`, pipe waits, or retry sleeps. */
static int sm_ct_lock_marker(const char *marker_path, bool create_parents) {
    char lock_path[PATH_MAX];
    if (!sm_ct_build_lock_path(marker_path, lock_path)) {
        return -1;
    }
    if (create_parents && !sm_ct_mkdir_parents(marker_path)) {
        return -1;
    }
    int fd = -1;
    do {
        fd = open(lock_path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        return -1;
    }
    (void)fchmod(fd, 0600);

    uint64_t deadline = sm_ct_monotonic_ms() + (uint64_t)SM_CT_LOCK_TIMEOUT_MS;
    for (;;) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
            return fd;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno != EWOULDBLOCK && errno != EAGAIN) {
            sm_ct_close_fd(&fd);
            return -1;
        }
        if (sm_ct_monotonic_ms() >= deadline) {
            sm_ct_close_fd(&fd);
            return -1;
        }
        sm_ct_sleep_ms(2u);
    }
}

static void sm_ct_unlock_marker(int *lock_fd) {
    if (lock_fd != NULL && *lock_fd >= 0) {
        while (flock(*lock_fd, LOCK_UN) < 0 && errno == EINTR) {
            /* retry */
        }
        sm_ct_close_fd(lock_fd);
    }
}

/* Removes `marker_path` only while it names `(expected_agent_pid,
 * expected_watchdog_pid)`, never a newer agent's record. Caller holds the
 * sibling marker lock. Allocation-free and async-signal-safe. */
static void sm_ct_remove_marker_of(
    const char *marker_path,
    uint32_t expected_agent_pid,
    uint32_t expected_watchdog_pid
) {
    if (marker_path == NULL || marker_path[0] == '\0'
        || expected_agent_pid == 0u || expected_watchdog_pid == 0u) {
        return;
    }
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;
    if (sm_ct_read_marker(marker_path, &agent_pid, &watchdog_pid)
        && agent_pid == expected_agent_pid
        && watchdog_pid == expected_watchdog_pid) {
        (void)unlink(marker_path);
    }
}

/* ========================================================================= */
/* 2. SkyLight symbolic hotkey disable and independent dual-hotkey restore   */
/* ========================================================================= */

typedef int32_t (*SmCtSetSymbolicFn)(uint32_t hotkey, bool enabled);
typedef bool (*SmCtIsSymbolicFn)(uint32_t hotkey);

typedef struct SmCtSkyLightFns {
    SmCtSetSymbolicFn set_enabled;
    SmCtIsSymbolicFn is_enabled;
} SmCtSkyLightFns;

static const SmCtSkyLightFns *sm_ct_skylight_fns(void) {
    static SmCtSkyLightFns s_fns = { NULL, NULL };
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        void *set_sym = dlsym(RTLD_DEFAULT, "CGSSetSymbolicHotKeyEnabled");
        void *is_sym = dlsym(RTLD_DEFAULT, "CGSIsSymbolicHotKeyEnabled");
        if (set_sym == NULL || is_sym == NULL) {
            void *handle = dlopen(
                "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                RTLD_LAZY | RTLD_LOCAL
            );
            if (handle != NULL) {
                if (set_sym == NULL) {
                    set_sym = dlsym(handle, "CGSSetSymbolicHotKeyEnabled");
                }
                if (is_sym == NULL) {
                    is_sym = dlsym(handle, "CGSIsSymbolicHotKeyEnabled");
                }
            }
        }
        s_fns.set_enabled = (SmCtSetSymbolicFn)set_sym;
        s_fns.is_enabled = (SmCtIsSymbolicFn)is_sym;
    });
    if (s_fns.set_enabled == NULL || s_fns.is_enabled == NULL) {
        return NULL;
    }
    return &s_fns;
}

static int32_t sm_ct_disable_symbolic_hotkeys(uint32_t *out_hotkey, int32_t *out_cg_status) {
    if (out_hotkey != NULL) {
        *out_hotkey = 0u;
    }
    if (out_cg_status != NULL) {
        *out_cg_status = 0;
    }
    const SmCtSkyLightFns *fns = sm_ct_skylight_fns();
    if (fns == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    const uint32_t hotkeys[2] = { SM_CT_SYMBOLIC_FORWARD, SM_CT_SYMBOLIC_BACKWARD };
    for (size_t i = 0; i < 2u; i++) {
        int32_t status = fns->set_enabled(hotkeys[i], false);
        if (status != 0) {
            if (out_hotkey != NULL) {
                *out_hotkey = hotkeys[i];
            }
            if (out_cg_status != NULL) {
                *out_cg_status = status;
            }
            return SM_ERR_FAILED;
        }
    }
    return SM_OK;
}

/* Attempts to enable BOTH symbolic hotkeys independently (never stops after a
 * failure on hotkey 1), then confirms BOTH read back as enabled. Returns
 * `SM_OK` only when both calls succeeded and both read back on. */
static int32_t sm_ct_restore_both_with(
    SmCtSetSymbolicFn set_fn,
    SmCtIsSymbolicFn is_fn,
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
    const uint32_t hotkeys[2] = { SM_CT_SYMBOLIC_FORWARD, SM_CT_SYMBOLIC_BACKWARD };
    bool had_failure = false;
    uint32_t first_hk = 0u;
    int32_t first_status = 0;
    for (size_t i = 0; i < 2u; i++) {
        int32_t status = set_fn(hotkeys[i], true);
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
    bool forward_on = is_fn(SM_CT_SYMBOLIC_FORWARD);
    bool backward_on = is_fn(SM_CT_SYMBOLIC_BACKWARD);
    if (!forward_on || !backward_on) {
        if (out_hotkey != NULL) {
            *out_hotkey = !forward_on ? SM_CT_SYMBOLIC_FORWARD : SM_CT_SYMBOLIC_BACKWARD;
        }
        return SM_RESTORE_READBACK_OFF;
    }
    return SM_OK;
}

static int32_t sm_ct_restore_symbolic_hotkeys_once(
    uint32_t *out_hotkey,
    int32_t *out_cg_status
) {
    const SmCtSkyLightFns *fns = sm_ct_skylight_fns();
    if (fns == NULL) {
        if (out_hotkey != NULL) {
            *out_hotkey = 0u;
        }
        if (out_cg_status != NULL) {
            *out_cg_status = 0;
        }
        return SM_ERR_UNAVAILABLE;
    }
    return sm_ct_restore_both_with(fns->set_enabled, fns->is_enabled, out_hotkey, out_cg_status);
}

/* ========================================================================= */
/* 3. Watchdog process loop (`--symbolic-hotkey-watchdog`)                   */
/* ========================================================================= */

typedef enum SmCtDryRunMode {
    SM_CT_DRY_NONE = 0,
    SM_CT_DRY_OK = 1,
    SM_CT_DRY_FAIL = 2,
    SM_CT_DRY_READBACK_OFF = 3,
    SM_CT_DRY_FAIL_THEN_OK = 4,
} SmCtDryRunMode;

static void sm_ct_ignore_watchdog_signals(void) {
    const int signals[4] = { SIGINT, SIGTERM, SIGHUP, SIGPIPE };
    for (size_t i = 0; i < 4u; i++) {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = SIG_IGN;
        (void)sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        (void)sigaction(signals[i], &sa, NULL);
    }
}

static void sm_ct_write_dry_run_bytes(
    const char *record_path,
    const char *bytes,
    size_t len,
    bool append
) {
    if (record_path == NULL) {
        return;
    }
    int flags = O_WRONLY | O_CREAT | O_CLOEXEC | (append ? O_APPEND : O_TRUNC);
    int fd = -1;
    do {
        fd = open(record_path, flags, 0600);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        return;
    }
    (void)sm_ct_write_all(fd, bytes, len);
    sm_ct_close_fd(&fd);
}

static int32_t sm_ct_dry_run_restore(
    SmCtDryRunMode mode,
    const char *record_path,
    uint32_t attempt
) {
    static const char kRestored[] = "restored\n";
    switch (mode) {
        case SM_CT_DRY_OK:
            sm_ct_write_dry_run_bytes(record_path, kRestored, sizeof(kRestored) - 1u, false);
            return SM_OK;
        case SM_CT_DRY_FAIL:
            sm_ct_write_dry_run_bytes(record_path, "f", 1u, true);
            return SM_ERR_FAILED;
        case SM_CT_DRY_READBACK_OFF:
            sm_ct_write_dry_run_bytes(record_path, "r", 1u, true);
            return SM_RESTORE_READBACK_OFF;
        case SM_CT_DRY_FAIL_THEN_OK:
            if (attempt == 0u) {
                return SM_ERR_FAILED;
            }
            if (attempt == 1u) {
                return SM_RESTORE_READBACK_OFF;
            }
            sm_ct_write_dry_run_bytes(record_path, kRestored, sizeof(kRestored) - 1u, false);
            return SM_OK;
        case SM_CT_DRY_NONE:
            break;
    }
    return SM_ERR_INVALID;
}

/* Performs watchdog EOF recovery under the sibling marker `flock`.
 * Skips restore and unlink (returning `SM_OK`) when the marker is missing or
 * belongs to a different `(agent_pid, watchdog_pid)`. Retries transient
 * failures and readback-off with short bounded backoff, releasing the lock
 * between attempts. Unlinks the marker ONLY when both hotkeys are confirmed on. */
static int32_t sm_ct_watchdog_recover_on_eof(
    const char *marker_path,
    uint32_t parent_pid,
    uint32_t self_pid,
    SmCtDryRunMode dry_mode,
    const char *dry_run_record
) {
    static const uint32_t kBackoffMs[SM_CT_RESTORE_ATTEMPTS - 1u] = { 25u, 50u, 100u };
    int32_t last_rc = SM_ERR_FAILED;

    for (uint32_t attempt = 0u; attempt < SM_CT_RESTORE_ATTEMPTS; attempt++) {
        int lock_fd = sm_ct_lock_marker(marker_path, false);
        if (lock_fd < 0) {
            struct stat st;
            if (lstat(marker_path, &st) != 0 && errno == ENOENT) {
                return SM_OK;
            }
            return SM_ERR_FAILED;
        }

        uint32_t marker_agent = 0u;
        uint32_t marker_watchdog = 0u;
        bool owned = (parent_pid > 1u)
            && sm_ct_read_marker(marker_path, &marker_agent, &marker_watchdog)
            && (marker_agent == parent_pid)
            && (marker_watchdog == self_pid);
        if (!owned) {
            sm_ct_unlock_marker(&lock_fd);
            return SM_OK;
        }

        int32_t rc = (dry_mode != SM_CT_DRY_NONE)
            ? sm_ct_dry_run_restore(dry_mode, dry_run_record, attempt)
            : sm_ct_restore_symbolic_hotkeys_once(NULL, NULL);
        if (rc == SM_OK) {
            (void)unlink(marker_path);
            sm_ct_unlock_marker(&lock_fd);
            return SM_OK;
        }
        sm_ct_unlock_marker(&lock_fd);
        last_rc = rc;

        if (rc == SM_ERR_UNAVAILABLE) {
            break;
        }
        if (attempt + 1u < SM_CT_RESTORE_ATTEMPTS) {
            sm_ct_sleep_ms(kBackoffMs[attempt]);
        }
    }
    return last_rc;
}

/* Runs the watchdog handshake and blocking pipe wait.
 * When `dry_mode != SM_CT_DRY_NONE`, calls ONLY async-signal-safe POSIX
 * functions and never touches SkyLight, Objective-C, or the heap. */
static int32_t sm_ct_watchdog_loop_fd(
    int ctrl_fd,
    int ready_fd,
    const char *marker_path,
    SmCtDryRunMode dry_mode,
    const char *dry_run_record
) {
    sm_ct_ignore_watchdog_signals();

    /* Capture the spawning agent PID before reporting ready (and therefore
     * before the parent can send `ACTIVATE` and die, reparenting us to pid 1). */
    uint32_t parent_pid = (uint32_t)getppid();
    uint32_t self_pid = (uint32_t)getpid();

    if (dry_mode == SM_CT_DRY_NONE) {
        /* Resolve SkyLight and open the WindowServer connection upfront so EOF
         * recovery costs a single call. Never report ready without SkyLight. */
        if (sm_ct_skylight_fns() == NULL || spaceman_mac_command_tab_enabled() < 0) {
            return SM_ERR_UNAVAILABLE;
        }
    }

    static const char kReady[] = "ready\n";
    if (!sm_ct_write_all(ready_fd, kReady, sizeof(kReady) - 1u)) {
        return SM_ERR_FAILED;
    }

    uint8_t chunk[64];
    char line[64];
    size_t line_len = 0u;
    bool line_overflow = false;
    bool activated = false;
    bool disarmed = false;

    while (!disarmed) {
        ssize_t n = read(ctrl_fd, chunk, sizeof(chunk));
        if (n == 0) {
            break; /* EOF: parent exited, crashed, or was SIGKILLed */
        }
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        for (ssize_t i = 0; i < n; i++) {
            uint8_t byte = chunk[i];
            if (byte == (uint8_t)'\n') {
                if (!line_overflow) {
                    if (line_len == 8u && memcmp(line, "ACTIVATE", 8u) == 0) {
                        activated = true;
                    } else if ((line_len == 6u && memcmp(line, "DISARM", 6u) == 0)
                               || (line_len == 4u && memcmp(line, "QUIT", 4u) == 0)) {
                        activated = false;
                        disarmed = true;
                        break;
                    }
                }
                line_len = 0u;
                line_overflow = false;
            } else if (!line_overflow) {
                if (line_len + 1u < sizeof(line)) {
                    line[line_len++] = (char)byte;
                } else {
                    line_overflow = true;
                }
            }
        }
    }

    if (activated && !disarmed) {
        return sm_ct_watchdog_recover_on_eof(
            marker_path, parent_pid, self_pid, dry_mode, dry_run_record
        );
    }
    return SM_OK;
}

int32_t spaceman_mac_run_symbolic_hotkey_watchdog(
    const uint8_t *marker_path,
    uint64_t marker_path_len,
    const uint8_t *dry_run_record,
    uint64_t dry_run_record_len
) {
    char marker_cstr[PATH_MAX];
    if (!sm_ct_copy_file_path(marker_path, marker_path_len, marker_cstr)) {
        return SM_ERR_INVALID;
    }
    char record_cstr[PATH_MAX];
    const char *record_ptr = NULL;
    SmCtDryRunMode dry_mode = SM_CT_DRY_NONE;
    if (dry_run_record_len > 0u) {
        if (!sm_ct_copy_file_path(dry_run_record, dry_run_record_len, record_cstr)) {
            return SM_ERR_INVALID;
        }
        record_ptr = record_cstr;
        dry_mode = SM_CT_DRY_OK;
    }
    return sm_ct_watchdog_loop_fd(
        STDIN_FILENO, STDOUT_FILENO, marker_cstr, dry_mode, record_ptr
    );
}

/* ========================================================================= */
/* 4. Watchdog spawn, bounded ready handshake, and bounded reaper            */
/* ========================================================================= */

static bool sm_ct_wait_ready(int ready_fd, int timeout_ms) {
    uint64_t deadline = sm_ct_monotonic_ms() + (uint64_t)timeout_ms;
    char buf[16];
    size_t got = 0u;
    static const char kReady[] = "ready\n";
    const size_t want = sizeof(kReady) - 1u;

    while (got < want) {
        uint64_t now = sm_ct_monotonic_ms();
        if (now >= deadline) {
            return false;
        }
        int remaining = (int)(deadline - now);
        struct pollfd pfd = {
            .fd = ready_fd,
            .events = POLLIN,
            .revents = 0,
        };
        int prc = poll(&pfd, 1, remaining);
        if (prc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (prc == 0) {
            return false;
        }
        ssize_t n = read(ready_fd, buf + got, want - got);
        if (n > 0) {
            got += (size_t)n;
        } else if (n == 0) {
            return false;
        } else if (errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return memcmp(buf, kReady, want) == 0;
}

static bool sm_ct_wait_exit_bounded(pid_t pid, uint32_t timeout_ms, int *out_status) {
    uint64_t deadline = sm_ct_monotonic_ms() + (uint64_t)timeout_ms;
    for (;;) {
        int status = 0;
        pid_t rc = waitpid(pid, &status, WNOHANG);
        if (rc > 0) {
            if (out_status != NULL) {
                *out_status = status;
            }
            return true;
        }
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (errno == ECHILD) {
                return true;
            }
            return false;
        }
        if (sm_ct_monotonic_ms() >= deadline) {
            return false;
        }
        sm_ct_sleep_ms(2u);
    }
}

static pthread_mutex_t g_ct_deferred_reap_lock = PTHREAD_MUTEX_INITIALIZER;
static pid_t g_ct_deferred_reap[SM_CT_DEFERRED_REAP_CAP] = { 0 };

static void sm_ct_drain_deferred_reaps_locked(void) {
    for (size_t i = 0u; i < SM_CT_DEFERRED_REAP_CAP; i++) {
        pid_t pid = g_ct_deferred_reap[i];
        if (pid <= 1) {
            g_ct_deferred_reap[i] = 0;
            continue;
        }
        for (;;) {
            int status = 0;
            pid_t rc = waitpid(pid, &status, WNOHANG);
            if (rc > 0 || (rc < 0 && errno == ECHILD)) {
                g_ct_deferred_reap[i] = 0;
                break;
            }
            if (rc < 0 && errno == EINTR) {
                continue;
            }
            break;
        }
    }
}

static void sm_ct_drain_deferred_reaps(void) {
    (void)pthread_mutex_lock(&g_ct_deferred_reap_lock);
    sm_ct_drain_deferred_reaps_locked();
    (void)pthread_mutex_unlock(&g_ct_deferred_reap_lock);
}

static void sm_ct_defer_reap(pid_t pid) {
    if (pid <= 1) {
        return;
    }
    (void)pthread_mutex_lock(&g_ct_deferred_reap_lock);
    sm_ct_drain_deferred_reaps_locked();
    for (size_t i = 0u; i < SM_CT_DEFERRED_REAP_CAP; i++) {
        if (g_ct_deferred_reap[i] == pid) {
            (void)pthread_mutex_unlock(&g_ct_deferred_reap_lock);
            return;
        }
    }
    for (size_t i = 0u; i < SM_CT_DEFERRED_REAP_CAP; i++) {
        if (g_ct_deferred_reap[i] == 0) {
            g_ct_deferred_reap[i] = pid;
            break;
        }
    }
    (void)pthread_mutex_unlock(&g_ct_deferred_reap_lock);
}

static void sm_ct_reap_watchdog(pid_t pid, uint32_t timeout_ms) {
    if (pid <= 1) {
        return;
    }
    int status = 0;
    if (sm_ct_wait_exit_bounded(pid, timeout_ms, &status)) {
        return;
    }
    (void)kill(pid, SIGKILL);
    if (!sm_ct_wait_exit_bounded(pid, SM_CT_REAP_KILL_MS, &status)) {
        sm_ct_defer_reap(pid);
    }
}

static char *sm_ct_copy_executable_path(void) {
    uint32_t size = PATH_MAX;
    char *buf = (char *)malloc((size_t)size);
    if (buf == NULL) {
        return NULL;
    }
    if (_NSGetExecutablePath(buf, &size) == 0) {
        return buf;
    }
    char *grown = (char *)realloc(buf, (size_t)size + 1u);
    if (grown == NULL) {
        free(buf);
        return NULL;
    }
    if (_NSGetExecutablePath(grown, &size) != 0) {
        free(grown);
        return NULL;
    }
    return grown;
}

static int sm_ct_add_fd_action(posix_spawn_file_actions_t *fa, int src_fd, int dst_fd) {
    if (src_fd == dst_fd) {
        return posix_spawn_file_actions_addinherit_np(fa, dst_fd);
    }
    return posix_spawn_file_actions_adddup2(fa, src_fd, dst_fd);
}

static bool sm_ct_spawn_watchdog(
    const char *marker_path,
    pid_t *out_pid,
    int *out_ctrl_write_fd
) {
    *out_pid = -1;
    *out_ctrl_write_fd = -1;

    char *exe_path = sm_ct_copy_executable_path();
    if (exe_path == NULL) {
        return false;
    }

    int ctrl_pipe[2] = { -1, -1 };
    int ready_pipe[2] = { -1, -1 };
    if (!sm_ct_open_pipe_cloexec(ctrl_pipe) || !sm_ct_open_pipe_cloexec(ready_pipe)) {
        sm_ct_close_fd(&ctrl_pipe[0]);
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_close_fd(&ready_pipe[0]);
        sm_ct_close_fd(&ready_pipe[1]);
        free(exe_path);
        return false;
    }

    /* Avoid clobbering `ready_pipe[1]` if `STDIN_FILENO` was closed and reused. */
    if (ready_pipe[1] == STDIN_FILENO) {
        int moved = fcntl(ready_pipe[1], F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
        if (moved < 0) {
            sm_ct_close_fd(&ctrl_pipe[0]);
            sm_ct_close_fd(&ctrl_pipe[1]);
            sm_ct_close_fd(&ready_pipe[0]);
            sm_ct_close_fd(&ready_pipe[1]);
            free(exe_path);
            return false;
        }
        sm_ct_close_fd(&ready_pipe[1]);
        ready_pipe[1] = moved;
    }

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    bool fa_init = (posix_spawn_file_actions_init(&fa) == 0);
    bool attr_init = (posix_spawnattr_init(&attr) == 0);
    bool ok = fa_init && attr_init;

    if (ok) {
        short flags = (short)(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
        ok = (posix_spawnattr_setflags(&attr, flags) == 0)
            && (posix_spawnattr_setpgroup(&attr, 0) == 0)
            && (sm_ct_add_fd_action(&fa, ctrl_pipe[0], STDIN_FILENO) == 0)
            && (sm_ct_add_fd_action(&fa, ready_pipe[1], STDOUT_FILENO) == 0)
            && (posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0);
    }

    pid_t child = -1;
    if (ok) {
        char flag_arg[] = SM_CT_WATCHDOG_FLAG;
        char marker_arg[PATH_MAX];
        size_t mlen = strlen(marker_path);
        memcpy(marker_arg, marker_path, mlen + 1u);
        char *argv[4] = { exe_path, flag_arg, marker_arg, NULL };
        char **envp = *_NSGetEnviron();
        ok = (posix_spawn(&child, exe_path, &fa, &attr, argv, envp) == 0) && child > 0;
    }

    if (fa_init) {
        (void)posix_spawn_file_actions_destroy(&fa);
    }
    if (attr_init) {
        (void)posix_spawnattr_destroy(&attr);
    }
    free(exe_path);

    /* Close child ends in the parent immediately. */
    sm_ct_close_fd(&ctrl_pipe[0]);
    sm_ct_close_fd(&ready_pipe[1]);

    if (!ok) {
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_close_fd(&ready_pipe[0]);
        return false;
    }

    bool ready = sm_ct_wait_ready(ready_pipe[0], SM_CT_READY_TIMEOUT_MS);
    sm_ct_close_fd(&ready_pipe[0]);
    if (!ready) {
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_reap_watchdog(child, SM_CT_REAP_TIMEOUT_MS);
        return false;
    }

    *out_pid = child;
    *out_ctrl_write_fd = ctrl_pipe[1];
    return true;
}

/* ========================================================================= */
/* 5. Independent `'SPCT'` Carbon Command-Tab / Command-Shift-Tab handler    */
/* ========================================================================= */

static EventHandlerRef g_ct_handler = NULL;
static EventHotKeyRef g_ct_refs[2] = { NULL, NULL };

static void sm_ct_push_event(uint8_t sub, uint8_t arg) {
    uint8_t payload[2] = { sub, arg };
    (void)sm_event_push((uint16_t)SM_EVENT_COMMAND_TAB, 0u, payload, (uint32_t)sizeof(payload), true);
}

static OSStatus sm_ct_hotkey_handler(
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
    if (status != noErr || hotkey_id.signature != SM_CT_HOTKEY_SIGNATURE) {
        /* Leave `'SPMN'` and any other handler's hotkeys untouched. */
        return SM_CT_EVENT_NOT_HANDLED;
    }
    if (hotkey_id.id == SM_CT_HOTKEY_ID_BACKWARD) {
        sm_ct_push_event(SM_COMMAND_TAB_SUB_BACKWARD, 0u);
    } else if (hotkey_id.id == SM_CT_HOTKEY_ID_FORWARD) {
        sm_ct_push_event(SM_COMMAND_TAB_SUB_FORWARD, 0u);
    } else {
        return SM_CT_EVENT_NOT_HANDLED;
    }
    return noErr;
}

static void sm_ct_hotkeys_uninstall(void) {
    for (size_t i = 0; i < 2u; i++) {
        if (g_ct_refs[i] != NULL) {
            (void)UnregisterEventHotKey(g_ct_refs[i]);
            g_ct_refs[i] = NULL;
        }
    }
    if (g_ct_handler != NULL) {
        (void)RemoveEventHandler(g_ct_handler);
        g_ct_handler = NULL;
    }
}

static bool sm_ct_hotkeys_install(void) {
    sm_ct_hotkeys_uninstall();
    EventTargetRef target = GetEventDispatcherTarget();
    if (target == NULL) {
        return false;
    }
    EventTypeSpec event_type = {
        .eventClass = SM_CT_EVENT_CLASS_KEYB,
        .eventKind = SM_CT_EVENT_KIND_PRESSED,
    };
    EventHandlerRef handler = NULL;
    OSStatus status = InstallEventHandler(
        target,
        sm_ct_hotkey_handler,
        1u,
        &event_type,
        NULL,
        &handler
    );
    if (status != noErr || handler == NULL) {
        return false;
    }
    g_ct_handler = handler;

    const UInt32 modifiers[2] = {
        SM_CT_CARBON_COMMAND,
        SM_CT_CARBON_COMMAND | SM_CT_CARBON_SHIFT,
    };
    const UInt32 ids[2] = {
        SM_CT_HOTKEY_ID_FORWARD,
        SM_CT_HOTKEY_ID_BACKWARD,
    };
    for (size_t i = 0; i < 2u; i++) {
        EventHotKeyID hotkey_id = {
            .signature = SM_CT_HOTKEY_SIGNATURE,
            .id = ids[i],
        };
        EventHotKeyRef ref = NULL;
        OSStatus reg = RegisterEventHotKey(
            (UInt32)SM_CT_KEY_TAB,
            modifiers[i],
            hotkey_id,
            target,
            0u,
            &ref
        );
        if (reg != noErr || ref == NULL) {
            sm_ct_hotkeys_uninstall();
            return false;
        }
        g_ct_refs[i] = ref;
    }
    return true;
}

/* ========================================================================= */
/* 6. Scoped HID `CGEventTap` and layout-aware letter resolution             */
/* ========================================================================= */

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

static uint64_t sm_ct_fnv1a(uint64_t seed, const uint8_t *bytes, size_t len) {
    uint64_t hash = seed;
    for (size_t i = 0; i < len; i++) {
        hash ^= (uint64_t)bytes[i];
        hash *= SM_CT_FNV1A_PRIME;
    }
    return hash;
}

static int sm_ct_tis_layout_data(
    TISInputSourceRef source,
    const uint8_t **out_bytes,
    size_t *out_len
) {
    *out_bytes = NULL;
    *out_len = 0u;
    CFTypeRef raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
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

static bool sm_ct_hash_source_id(TISInputSourceRef source, uint64_t *io_hash) {
    CFTypeRef raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    if (raw == NULL || CFGetTypeID(raw) != CFStringGetTypeID()) {
        return false;
    }
    CFStringRef str = (CFStringRef)raw;
    char buf[256];
    if (CFStringGetCString(str, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        *io_hash = sm_ct_fnv1a(*io_hash, (const uint8_t *)buf, strlen(buf));
        uint8_t sep = 0u;
        *io_hash = sm_ct_fnv1a(*io_hash, &sep, 1u);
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
        *io_hash = sm_ct_fnv1a(*io_hash, (const uint8_t *)heap, strlen(heap));
        uint8_t sep = 0u;
        *io_hash = sm_ct_fnv1a(*io_hash, &sep, 1u);
    }
    free(heap);
    return ok;
}

static bool sm_ct_translate_one(
    const UCKeyboardLayout *layout,
    uint16_t key_code,
    UInt32 modifier_state,
    UInt32 keyboard_type,
    OptionBits options,
    bool *out_has_scalar,
    uint32_t *out_scalar,
    UInt32 *out_dead_state
) {
    UInt32 dead_state = 0u;
    UniCharCount actual_len = 0u;
    UniChar utf16[16];
    memset(utf16, 0, sizeof(utf16));
    OSStatus status = UCKeyTranslate(
        layout,
        (UInt16)key_code,
        (UInt16)kUCKeyActionDown,
        modifier_state,
        keyboard_type,
        options,
        &dead_state,
        (UniCharCount)(sizeof(utf16) / sizeof(utf16[0])),
        &actual_len,
        utf16
    );
    if (status != noErr || actual_len > (UniCharCount)(sizeof(utf16) / sizeof(utf16[0]))) {
        return false;
    }
    *out_dead_state = dead_state;
    *out_has_scalar = false;
    *out_scalar = 0u;
    if (actual_len == 1u && (utf16[0] < 0xD800u || utf16[0] > 0xDFFFu)) {
        *out_has_scalar = true;
        *out_scalar = (uint32_t)utf16[0];
    }
    return true;
}

static bool sm_ct_collect_outputs(
    const uint8_t *layout_bytes,
    UInt32 keyboard_type,
    SmCtKeyOutput *out,
    size_t *out_count
) {
    const UCKeyboardLayout *layout = (const UCKeyboardLayout *)(const void *)layout_bytes;
    size_t count = 0u;
    for (uint16_t key_code = 0u; key_code < SM_CT_VIRTUAL_KEY_COUNT; key_code++) {
        for (uint32_t s = 0u; s < 2u; s++) {
            bool shift = (s == 1u);
            UInt32 state = shift ? SM_CT_UC_SHIFT_STATE : 0u;
            bool has_scalar = false;
            uint32_t scalar = 0u;
            UInt32 ignored_dead = 0u;
            if (!sm_ct_translate_one(
                    layout, key_code, state, keyboard_type,
                    kUCKeyTranslateNoDeadKeysMask,
                    &has_scalar, &scalar, &ignored_dead
                )) {
                return false;
            }
            if (!has_scalar) {
                continue;
            }
            bool ignored_has = false;
            uint32_t ignored_scalar = 0u;
            UInt32 dead_state = 0u;
            if (!sm_ct_translate_one(
                    layout, key_code, state, keyboard_type,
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

static SmCtTapState g_ct_tap = {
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
static void sm_ct_refresh_letters(void) {
    TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
    TISInputSourceRef layout = TISCopyCurrentKeyboardLayoutInputSource();
    TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    bool ok = false;

    if (selected == NULL || layout == NULL || ascii == NULL) {
        goto done;
    }

    const uint8_t *typing_bytes = NULL;
    size_t typing_len = 0u;
    int typing_rc = sm_ct_tis_layout_data(selected, &typing_bytes, &typing_len);
    if (typing_rc == 0) {
        typing_rc = sm_ct_tis_layout_data(layout, &typing_bytes, &typing_len);
    }
    const uint8_t *ascii_bytes = NULL;
    size_t ascii_len = 0u;
    int ascii_rc = sm_ct_tis_layout_data(ascii, &ascii_bytes, &ascii_len);
    if (typing_rc <= 0 || ascii_rc <= 0) {
        goto done;
    }

    uint64_t id_hash = SM_CT_FNV1A_OFFSET;
    if (!sm_ct_hash_source_id(selected, &id_hash)
        || !sm_ct_hash_source_id(layout, &id_hash)
        || !sm_ct_hash_source_id(ascii, &id_hash)) {
        goto done;
    }
    uint64_t primary_hash = sm_ct_fnv1a(SM_CT_FNV1A_OFFSET, typing_bytes, typing_len);
    uint64_t ascii_hash = sm_ct_fnv1a(SM_CT_FNV1A_OFFSET, ascii_bytes, ascii_len);

    if (g_ct_tap.has_fingerprint
        && g_ct_tap.fingerprint_hash == id_hash
        && g_ct_tap.primary_hash == primary_hash
        && g_ct_tap.ascii_hash == ascii_hash) {
        ok = true;
        goto done;
    }

    SmCtKeyOutput primary_out[SM_CT_VIRTUAL_KEY_COUNT * 2u];
    SmCtKeyOutput ascii_out[SM_CT_VIRTUAL_KEY_COUNT * 2u];
    size_t primary_count = 0u;
    size_t ascii_count = 0u;
    UInt32 keyboard_type = (UInt32)LMGetKbdType();
    if (!sm_ct_collect_outputs(typing_bytes, keyboard_type, primary_out, &primary_count)
        || !sm_ct_collect_outputs(ascii_bytes, keyboard_type, ascii_out, &ascii_count)) {
        goto done;
    }

    g_ct_tap.letters = (SmCtLetterKeys){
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
    g_ct_tap.has_fingerprint = true;
    g_ct_tap.fingerprint_hash = id_hash;
    g_ct_tap.primary_hash = primary_hash;
    g_ct_tap.ascii_hash = ascii_hash;
    ok = true;

done:
    if (!ok) {
        g_ct_tap.letters = sm_ct_letters_empty();
        g_ct_tap.has_fingerprint = false;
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
    atomic_store_explicit(&g_ct_tap.enabled, false, memory_order_release);
    g_ct_tap.command_held = false;
    if (g_ct_tap.tap != NULL) {
        CGEventTapEnable(g_ct_tap.tap, false);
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
        if (!atomic_exchange_explicit(&g_ct_tap.enabled, false, memory_order_acq_rel)) {
            return event;
        }
        g_ct_tap.command_held = false;
        uint8_t reason = (type == kCGEventTapDisabledByTimeout)
            ? SM_COMMAND_TAB_DISABLE_TIMEOUT
            : SM_COMMAND_TAB_DISABLE_USER;
        sm_ct_push_event(SM_COMMAND_TAB_SUB_TAP_DISABLED, reason);
        return event;
    }
    if (!atomic_load_explicit(&g_ct_tap.enabled, memory_order_acquire) || event == NULL) {
        return event;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    if (type == kCGEventFlagsChanged) {
        bool cmd_now = (flags & kCGEventFlagMaskCommand) != 0;
        if (g_ct_tap.command_held && !cmd_now) {
            sm_ct_tap_stop_intercepting();
            sm_ct_push_event(SM_COMMAND_TAB_SUB_COMMAND_UP, 0u);
        } else if (cmd_now) {
            g_ct_tap.command_held = true;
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
    if (!sm_ct_map_switcher_key(&g_ct_tap.letters, key_code, shift, &sub, &arg, &repeats)) {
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

static void sm_ct_tap_destroy(void) {
    sm_ct_tap_stop_intercepting();
    if (g_ct_tap.source != NULL) {
        CFRunLoopRef main_loop = CFRunLoopGetMain();
        if (main_loop != NULL) {
            CFRunLoopRemoveSource(main_loop, g_ct_tap.source, kCFRunLoopCommonModes);
        }
        CFRelease(g_ct_tap.source);
        g_ct_tap.source = NULL;
    }
    if (g_ct_tap.tap != NULL) {
        CFMachPortInvalidate(g_ct_tap.tap);
        CFRelease(g_ct_tap.tap);
        g_ct_tap.tap = NULL;
    }
    g_ct_tap.letters = sm_ct_letters_empty();
    g_ct_tap.has_fingerprint = false;
}

static bool sm_ct_tap_create_disabled(void) {
    if (g_ct_tap.tap != NULL && g_ct_tap.source != NULL) {
        return true;
    }
    if (g_ct_tap.tap != NULL || g_ct_tap.source != NULL) {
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
    g_ct_tap.tap = tap;
    g_ct_tap.source = source;
    atomic_store_explicit(&g_ct_tap.enabled, false, memory_order_release);
    g_ct_tap.command_held = false;
    CFRunLoopAddSource(main_loop, source, kCFRunLoopCommonModes);
    return true;
}

/* ========================================================================= */
/* 7. Public guard lifecycle, recovery, and app quit/hide (main thread)      */
/* ========================================================================= */

typedef struct SmCtGuardState {
    bool armed;
    bool symbolic_off;
    bool watchdog_reaped;
    int ctrl_fd;
    pid_t watchdog_pid;
    char marker_path[PATH_MAX];
} SmCtGuardState;

static SmCtGuardState g_ct_guard = {
    .armed = false,
    .symbolic_off = false,
    .watchdog_reaped = false,
    .ctrl_fd = -1,
    .watchdog_pid = -1,
    .marker_path = { 0 },
};

static void sm_ct_guard_reset(void) {
    g_ct_guard.armed = false;
    g_ct_guard.symbolic_off = false;
    g_ct_guard.watchdog_reaped = false;
    g_ct_guard.ctrl_fd = -1;
    g_ct_guard.watchdog_pid = -1;
    g_ct_guard.marker_path[0] = '\0';
}

static bool sm_ct_holds_own_marker(const char *marker_path) {
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;
    return sm_ct_read_marker(marker_path, &agent_pid, &watchdog_pid)
        && agent_pid == (uint32_t)getpid();
}

static int32_t sm_ct_release_watchdog_and_symbolic(
    bool symbolic_off,
    const char *marker_path,
    pid_t watchdog_pid,
    bool watchdog_reaped,
    int *ctrl_fd
) {
    int32_t restore_rc = SM_OK;
    if (symbolic_off) {
        uint32_t self_pid = (uint32_t)getpid();
        uint32_t hk = 0u;
        int32_t cg_status = 0;
        int lock_fd = sm_ct_lock_marker(marker_path, false);
        if (lock_fd < 0) {
            struct stat st;
            if (lstat(marker_path, &st) != 0 && errno == ENOENT) {
                /* Parent directory or marker vanished; still try to restore
                 * both symbolic hotkeys without touching any marker file. */
                restore_rc = sm_ct_restore_symbolic_hotkeys_once(&hk, &cg_status);
            } else {
                restore_rc = SM_ERR_FAILED;
            }
        } else {
            uint32_t marker_agent = 0u;
            uint32_t marker_watchdog = 0u;
            bool readable = sm_ct_read_marker(marker_path, &marker_agent, &marker_watchdog);
            bool superseded = readable
                && (marker_agent != self_pid
                    || (watchdog_pid > 0 && marker_watchdog != (uint32_t)watchdog_pid));
            if (superseded) {
                /* A newer agent owns the marker; leave its hotkeys and marker alone. */
                restore_rc = SM_OK;
            } else {
                restore_rc = sm_ct_restore_symbolic_hotkeys_once(&hk, &cg_status);
                if (restore_rc == SM_OK && watchdog_pid > 0) {
                    sm_ct_remove_marker_of(marker_path, self_pid, (uint32_t)watchdog_pid);
                }
            }
            sm_ct_unlock_marker(&lock_fd);
        }

        if (restore_rc == SM_OK) {
            if (ctrl_fd != NULL && *ctrl_fd >= 0) {
                static const char kDisarm[] = "DISARM\n";
                (void)sm_ct_write_all(*ctrl_fd, kDisarm, sizeof(kDisarm) - 1u);
            }
        } else if (restore_rc == SM_RESTORE_READBACK_OFF) {
            /* Leave the marker and omit DISARM so the watchdog retries restore
             * as soon as its control pipe closes below. */
            sm_log("command tab: native Command-Tab still reads as off after restore (hotkey %u); keeping marker for retry",
                   (unsigned int)hk);
        } else {
            /* Leave the marker and omit DISARM so the watchdog retries restore
             * as soon as its control pipe closes below. */
            sm_log("command tab: could not turn native Command-Tab back on (hotkey %u, status %d)",
                   (unsigned int)hk, (int)cg_status);
        }
    } else if (ctrl_fd != NULL && *ctrl_fd >= 0) {
        static const char kDisarm[] = "DISARM\n";
        (void)sm_ct_write_all(*ctrl_fd, kDisarm, sizeof(kDisarm) - 1u);
    }

    sm_ct_close_fd(ctrl_fd);
    if (watchdog_pid > 0 && !watchdog_reaped) {
        uint32_t wait_ms = (restore_rc == SM_OK) ? SM_CT_REAP_TIMEOUT_MS : SM_CT_REAP_RESTORE_MS;
        sm_ct_reap_watchdog(watchdog_pid, wait_ms);
    }
    return restore_rc;
}

int32_t spaceman_mac_command_tab_arm(
    const uint8_t *marker_path,
    uint64_t marker_path_len,
    uint32_t *out_watchdog_pid,
    uint8_t *out_tap_ready
) {
    if (out_watchdog_pid != NULL) {
        *out_watchdog_pid = 0u;
    }
    if (out_tap_ready != NULL) {
        *out_tap_ready = 0u;
    }
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    sm_ct_drain_deferred_reaps();
    char marker_cstr[PATH_MAX];
    if (!sm_ct_copy_file_path(marker_path, marker_path_len, marker_cstr)) {
        return SM_ERR_INVALID;
    }
    if (g_ct_guard.armed) {
        if (out_watchdog_pid != NULL && g_ct_guard.watchdog_pid > 0) {
            *out_watchdog_pid = (uint32_t)g_ct_guard.watchdog_pid;
        }
        if (out_tap_ready != NULL) {
            *out_tap_ready = (g_ct_tap.tap != NULL) ? 1u : 0u;
        }
        return SM_COMMAND_TAB_ARMED;
    }

    /* Respect already-off (e.g. AltTab) before spawning any watchdog. */
    int32_t enabled = spaceman_mac_command_tab_enabled();
    if (enabled < 0) {
        return SM_ERR_UNAVAILABLE;
    }
    bool own_marker = sm_ct_holds_own_marker(marker_cstr);
    if (enabled == 0 && !own_marker) {
        return SM_COMMAND_TAB_ALREADY_DISABLED;
    }

    /* Spawn and wait for `ready\n` outside the marker lock (never hold `flock`
     * across `poll` or pipe waits). */
    pid_t wd_pid = -1;
    int ctrl_fd = -1;
    if (!sm_ct_spawn_watchdog(marker_cstr, &wd_pid, &ctrl_fd)) {
        return SM_ERR_FAILED;
    }

    /* Serialize marker check + write + ACTIVATE + symbolic disable against any
     * retiring watchdog or startup recovery. */
    int lock_fd = sm_ct_lock_marker(marker_cstr, true);
    if (lock_fd < 0) {
        (void)sm_ct_release_watchdog_and_symbolic(false, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_ERR_FAILED;
    }

    /* Re-check after the watchdog finished starting in case another app turned
     * native Command-Tab off during the handshake. */
    enabled = spaceman_mac_command_tab_enabled();
    own_marker = sm_ct_holds_own_marker(marker_cstr);
    if (enabled < 0) {
        sm_ct_unlock_marker(&lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic(false, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_ERR_UNAVAILABLE;
    }
    if (enabled == 0 && !own_marker) {
        sm_ct_unlock_marker(&lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic(false, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_COMMAND_TAB_ALREADY_DISABLED;
    }

    uint32_t agent_pid = (uint32_t)getpid();
    uint32_t watchdog_u32 = (uint32_t)wd_pid;
    if (!sm_ct_write_marker_atomic(marker_cstr, agent_pid, watchdog_u32)) {
        sm_ct_unlock_marker(&lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic(false, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_ERR_FAILED;
    }

    /* Arm the watchdog BEFORE disabling symbolic hotkeys: buffered bytes in the
     * pipe outlive this process even on an immediate SIGKILL. */
    static const char kActivate[] = "ACTIVATE\n";
    if (!sm_ct_write_all(ctrl_fd, kActivate, sizeof(kActivate) - 1u)) {
        sm_ct_remove_marker_of(marker_cstr, agent_pid, watchdog_u32);
        sm_ct_unlock_marker(&lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic(false, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_ERR_FAILED;
    }

    uint32_t failed_hk = 0u;
    int32_t cg_status = 0;
    int32_t disable_rc = sm_ct_disable_symbolic_hotkeys(&failed_hk, &cg_status);
    sm_ct_unlock_marker(&lock_fd);
    if (disable_rc != SM_OK) {
        /* Always restore both in case hotkey 1 turned off before hotkey 2 failed. */
        (void)sm_ct_release_watchdog_and_symbolic(true, marker_cstr, wd_pid, false, &ctrl_fd);
        return disable_rc;
    }

    /* Register `'SPCT'` ONLY after symbolic hotkeys are disabled. */
    if (!sm_ct_hotkeys_install()) {
        (void)sm_ct_release_watchdog_and_symbolic(true, marker_cstr, wd_pid, false, &ctrl_fd);
        return SM_ERR_FAILED;
    }

    /* Create the scoped HID tap disabled; matches oracle where a missing tap
     * is logged while Carbon Command-Tab remains armed. */
    bool tap_ready = sm_ct_tap_create_disabled();
    if (!tap_ready) {
        sm_log("command tab: switcher keys unavailable (Accessibility required)");
    }

    g_ct_guard.armed = true;
    g_ct_guard.symbolic_off = true;
    g_ct_guard.watchdog_reaped = false;
    g_ct_guard.ctrl_fd = ctrl_fd;
    g_ct_guard.watchdog_pid = wd_pid;
    memcpy(g_ct_guard.marker_path, marker_cstr, strlen(marker_cstr) + 1u);

    if (out_watchdog_pid != NULL) {
        *out_watchdog_pid = watchdog_u32;
    }
    if (out_tap_ready != NULL) {
        *out_tap_ready = tap_ready ? 1u : 0u;
    }
    return SM_COMMAND_TAB_ARMED;
}

int32_t spaceman_mac_command_tab_disarm(void) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    sm_ct_drain_deferred_reaps();
    /* Teardown order matches oracle: tap -> Carbon `'SPCT'` -> symbolic guard. */
    sm_ct_tap_destroy();
    sm_ct_hotkeys_uninstall();
    if (!g_ct_guard.armed) {
        return SM_OK;
    }
    bool symbolic_off = g_ct_guard.symbolic_off;
    bool reaped = g_ct_guard.watchdog_reaped;
    pid_t wd_pid = g_ct_guard.watchdog_pid;
    int ctrl_fd = g_ct_guard.ctrl_fd;
    char marker_cstr[PATH_MAX];
    memcpy(marker_cstr, g_ct_guard.marker_path, sizeof(marker_cstr));
    sm_ct_guard_reset();

    return sm_ct_release_watchdog_and_symbolic(
        symbolic_off, marker_cstr, wd_pid, reaped, &ctrl_fd
    );
}

uint8_t spaceman_mac_command_tab_watchdog_alive(void) {
    if (!sm_is_main_thread()) {
        return 0u;
    }
    sm_ct_drain_deferred_reaps();
    if (!g_ct_guard.armed || g_ct_guard.watchdog_reaped || g_ct_guard.watchdog_pid <= 0) {
        return 0u;
    }
    for (;;) {
        int status = 0;
        pid_t rc = waitpid(g_ct_guard.watchdog_pid, &status, WNOHANG);
        if (rc == 0) {
            return 1u;
        }
        if (rc > 0) {
            g_ct_guard.watchdog_reaped = true;
            return 0u;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == ECHILD) {
            g_ct_guard.watchdog_reaped = true;
        }
        return 0u;
    }
}

int32_t spaceman_mac_command_tab_tap_set_enabled(uint8_t enabled) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    bool want = (enabled != 0u);
    if (!want) {
        bool was_enabled = atomic_exchange_explicit(&g_ct_tap.enabled, false, memory_order_acq_rel);
        g_ct_tap.command_held = false;
        if (g_ct_tap.tap != NULL && (was_enabled || CGEventTapIsEnabled(g_ct_tap.tap))) {
            CGEventTapEnable(g_ct_tap.tap, false);
        }
        return SM_OK;
    }
    if (!g_ct_guard.armed) {
        atomic_store_explicit(&g_ct_tap.enabled, false, memory_order_release);
        g_ct_tap.command_held = false;
        return SM_ERR_UNAVAILABLE;
    }
    if ((g_ct_tap.tap == NULL || g_ct_tap.source == NULL) && !sm_ct_tap_create_disabled()) {
        atomic_store_explicit(&g_ct_tap.enabled, false, memory_order_release);
        g_ct_tap.command_held = false;
        return SM_ERR_PERMISSION;
    }
    if (atomic_load_explicit(&g_ct_tap.enabled, memory_order_acquire)
        && CGEventTapIsEnabled(g_ct_tap.tap)) {
        return SM_OK;
    }
    sm_ct_refresh_letters();
    g_ct_tap.command_held = true;
    atomic_store_explicit(&g_ct_tap.enabled, true, memory_order_release);
    CGEventTapEnable(g_ct_tap.tap, true);
    if (!CGEventTapIsEnabled(g_ct_tap.tap)) {
        atomic_store_explicit(&g_ct_tap.enabled, false, memory_order_release);
        g_ct_tap.command_held = false;
        return SM_ERR_FAILED;
    }
    return SM_OK;
}

int32_t spaceman_mac_command_tab_recover(
    const uint8_t *marker_path,
    uint64_t marker_path_len,
    uint8_t *out_had_marker,
    uint8_t *out_readable,
    uint32_t *out_agent_pid,
    uint32_t *out_hotkey,
    int32_t *out_cg_error
) {
    if (out_had_marker != NULL) {
        *out_had_marker = 0u;
    }
    if (out_readable != NULL) {
        *out_readable = 0u;
    }
    if (out_agent_pid != NULL) {
        *out_agent_pid = 0u;
    }
    if (out_hotkey != NULL) {
        *out_hotkey = 0u;
    }
    if (out_cg_error != NULL) {
        *out_cg_error = 0;
    }
    char marker_cstr[PATH_MAX];
    if (!sm_ct_copy_file_path(marker_path, marker_path_len, marker_cstr)) {
        return SM_ERR_INVALID;
    }
    /* Avoid creating a sibling lockfile when no marker exists at all. */
    struct stat st;
    if (lstat(marker_cstr, &st) != 0) {
        if (errno == ENOENT) {
            return SM_OK;
        }
        return SM_ERR_FAILED;
    }
    int lock_fd = sm_ct_lock_marker(marker_cstr, false);
    if (lock_fd < 0) {
        return SM_ERR_FAILED;
    }
    if (lstat(marker_cstr, &st) != 0) {
        int err = errno;
        sm_ct_unlock_marker(&lock_fd);
        return (err == ENOENT) ? SM_OK : SM_ERR_FAILED;
    }
    if (out_had_marker != NULL) {
        *out_had_marker = 1u;
    }
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;
    if (sm_ct_read_marker(marker_cstr, &agent_pid, &watchdog_pid)) {
        if (out_readable != NULL) {
            *out_readable = 1u;
        }
        if (out_agent_pid != NULL) {
            *out_agent_pid = agent_pid;
        }
    }
    int32_t rc = sm_ct_restore_symbolic_hotkeys_once(out_hotkey, out_cg_error);
    if (rc == SM_OK) {
        (void)unlink(marker_cstr);
    }
    sm_ct_unlock_marker(&lock_fd);
    return rc;
}

static int32_t sm_ct_for_each_other_app(
    const uint8_t *bundle_id,
    uint64_t bundle_id_len,
    bool quit
) {
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
    }
    if (!sm_valid_bundle_id(bundle_id, bundle_id_len)) {
        return SM_ERR_INVALID;
    }
    @autoreleasepool {
        NSString *bundle = sm_nsstring_from_utf8(bundle_id, (size_t)bundle_id_len);
        if (bundle == nil || bundle.length == 0) {
            return SM_ERR_INVALID;
        }
        pid_t own = [NSRunningApplication currentApplication].processIdentifier;
        NSArray<NSRunningApplication *> *apps =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle];
        for (NSRunningApplication *app in apps) {
            pid_t pid = app.processIdentifier;
            if (pid <= 1 || pid == own || sm_is_own_pid((int32_t)pid)) {
                continue;
            }
            if (quit) {
                (void)[app terminate];
            } else {
                (void)[app hide];
            }
        }
    }
    return SM_OK;
}

int32_t spaceman_mac_quit_application(const uint8_t *bundle_id, uint64_t bundle_id_len) {
    return sm_ct_for_each_other_app(bundle_id, bundle_id_len, true);
}

int32_t spaceman_mac_hide_application(const uint8_t *bundle_id, uint64_t bundle_id_len) {
    return sm_ct_for_each_other_app(bundle_id, bundle_id_len, false);
}

/* ========================================================================= */
/* 8. Hidden test-only hooks (dead-stripped from release binaries)           */
/* ========================================================================= */

static bool sm_ct_test_spawn_sleep_holder(int write_fd, pid_t *out_pid) {
    *out_pid = -1;
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    bool fa_init = (posix_spawn_file_actions_init(&fa) == 0);
    bool attr_init = (posix_spawnattr_init(&attr) == 0);
    bool ok = fa_init && attr_init;
    if (ok) {
        ok = (posix_spawnattr_setflags(&attr, (short)POSIX_SPAWN_CLOEXEC_DEFAULT) == 0)
            && (sm_ct_add_fd_action(&fa, write_fd, STDOUT_FILENO) == 0)
            && (posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0)
            && (posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0);
    }
    pid_t pid = -1;
    if (ok) {
        char prog[] = "/bin/sleep";
        char arg[] = "30";
        char *argv[3] = { prog, arg, NULL };
        char *envp[1] = { NULL };
        ok = (posix_spawn(&pid, prog, &fa, &attr, argv, envp) == 0) && pid > 0;
    }
    if (fa_init) {
        (void)posix_spawn_file_actions_destroy(&fa);
    }
    if (attr_init) {
        (void)posix_spawnattr_destroy(&attr);
    }
    if (ok) {
        *out_pid = pid;
    }
    return ok;
}

static uint32_t g_ct_test_set_mask = 0u;
static uint32_t g_ct_test_fail_mask = 0u;
static uint32_t g_ct_test_readback_mask = 0u;

static int32_t sm_ct_test_mock_set(uint32_t hotkey, bool enabled) {
    if (!enabled) {
        return 1001;
    }
    uint32_t bit = (hotkey == SM_CT_SYMBOLIC_FORWARD) ? 1u
        : (hotkey == SM_CT_SYMBOLIC_BACKWARD) ? 2u : 0u;
    g_ct_test_set_mask |= bit;
    return ((g_ct_test_fail_mask & bit) != 0u) ? 1000 : 0;
}

static bool sm_ct_test_mock_is(uint32_t hotkey) {
    uint32_t bit = (hotkey == SM_CT_SYMBOLIC_FORWARD) ? 1u
        : (hotkey == SM_CT_SYMBOLIC_BACKWARD) ? 2u : 0u;
    return (g_ct_test_readback_mask & bit) != 0u;
}

static bool sm_ct_test_fork_dry_watchdog(
    const char *marker_path,
    const char *record_path,
    SmCtDryRunMode dry_mode,
    pid_t *out_pid,
    int *out_ctrl_write_fd
) {
    *out_pid = -1;
    *out_ctrl_write_fd = -1;
    int ctrl_pipe[2] = { -1, -1 };
    int ready_pipe[2] = { -1, -1 };
    if (!sm_ct_open_pipe_cloexec(ctrl_pipe) || !sm_ct_open_pipe_cloexec(ready_pipe)) {
        sm_ct_close_fd(&ctrl_pipe[0]);
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_close_fd(&ready_pipe[0]);
        sm_ct_close_fd(&ready_pipe[1]);
        return false;
    }
    pid_t pid = fork();
    if (pid < 0) {
        sm_ct_close_fd(&ctrl_pipe[0]);
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_close_fd(&ready_pipe[0]);
        sm_ct_close_fd(&ready_pipe[1]);
        return false;
    }
    if (pid == 0) {
        /* Child: strictly async-signal-safe POSIX calls only; zero SkyLight. */
        (void)setpgid(0, 0);
        (void)close(ctrl_pipe[1]);
        (void)close(ready_pipe[0]);
        int32_t rc = sm_ct_watchdog_loop_fd(
            ctrl_pipe[0], ready_pipe[1], marker_path, dry_mode, record_path
        );
        (void)close(ctrl_pipe[0]);
        (void)close(ready_pipe[1]);
        _exit(rc == SM_OK ? 0 : 1);
    }
    (void)setpgid(pid, pid);
    sm_ct_close_fd(&ctrl_pipe[0]);
    sm_ct_close_fd(&ready_pipe[1]);
    if (!sm_ct_wait_ready(ready_pipe[0], SM_CT_READY_TIMEOUT_MS)) {
        sm_ct_close_fd(&ready_pipe[0]);
        sm_ct_close_fd(&ctrl_pipe[1]);
        sm_ct_reap_watchdog(pid, SM_CT_REAP_TIMEOUT_MS);
        return false;
    }
    sm_ct_close_fd(&ready_pipe[0]);
    *out_pid = pid;
    *out_ctrl_write_fd = ctrl_pipe[1];
    return true;
}

static bool sm_ct_test_file_equals(const char *path, const char *expected) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    char buf[64];
    ssize_t n = read(fd, buf, sizeof(buf));
    sm_ct_close_fd(&fd);
    size_t want = strlen(expected);
    return n == (ssize_t)want && memcmp(buf, expected, want) == 0;
}

/* Exercises the watchdog loop in dry-run mode (NEVER calls SkyLight or touches
 * the host Mac's real Command-Tab):
 *   1. SIGKILL of pipe holder AFTER `ACTIVATE\n` with matching `(agent_pid,
 *      watchdog_pid)` -> writes `restored\n`, removes its own mode-0600
 *      `command-tab.json`, creates mode-0600 `.lock`, exits 0 in < 2s.
 *   2. SIGKILL of pipe holder BEFORE `ACTIVATE\n` -> does NOT write record,
 *      leaves `command-tab.json` intact, exits 0 in < 2s.
 *   3. Clean `DISARM\n` AFTER `ACTIVATE\n` -> does NOT write record, exits 0.
 *   4. EOF AFTER `ACTIVATE\n` with a newer owner's marker (mismatched
 *      `watchdog_pid`, mismatched `agent_pid`, or missing marker) -> SKIPS
 *      restore, preserves any newer marker, exits 0.
 *   5. Injected failing restore (`SM_ERR_FAILED`) -> retries, RETAINS marker,
 *      exits non-zero.
 *   6. Injected readback-off restore (`SM_RESTORE_READBACK_OFF`) -> retries,
 *      RETAINS marker, exits non-zero.
 *   7. Injected transient failure then success -> writes `restored\n`, removes
 *      marker, exits 0.
 *   8. Pure `sm_ct_restore_both_with`: attempts hotkey 2 even when hotkey 1
 *      fails, and returns `SM_RESTORE_READBACK_OFF` when readback is off.
 * Returns `SM_OK` on pass, or a negative step code (`-101..-189`) on failure. */
SM_TEST_HOOK int32_t spaceman_mac_test_command_tab_watchdog(
    const uint8_t *tmp_dir,
    uint64_t tmp_dir_len
) {
    char dir[PATH_MAX];
    if (tmp_dir_len > 0u) {
        if (!sm_ct_copy_file_path(tmp_dir, tmp_dir_len, dir)) {
            return SM_ERR_INVALID;
        }
        char tmpl[PATH_MAX];
        int n = snprintf(tmpl, sizeof(tmpl), "%s/spaceman-ct-wd-XXXXXX", dir);
        if (n <= 0 || (size_t)n + 64u >= sizeof(tmpl)) {
            return SM_ERR_INVALID;
        }
        if (mkdtemp(tmpl) == NULL) {
            return -101;
        }
        memcpy(dir, tmpl, (size_t)n + 1u);
    } else {
        const char *base = getenv("TMPDIR");
        if (base == NULL || base[0] != '/') {
            base = "/private/tmp";
        }
        size_t blen = strlen(base);
        while (blen > 1u && base[blen - 1u] == '/') {
            blen -= 1u;
        }
        int n = snprintf(dir, sizeof(dir), "%.*s/spaceman-ct-wd-XXXXXX", (int)blen, base);
        if (n <= 0 || (size_t)n + 64u >= sizeof(dir)) {
            return -102;
        }
        if (mkdtemp(dir) == NULL) {
            return -103;
        }
    }

    char marker[PATH_MAX];
    char lock_path[PATH_MAX];
    char record[PATH_MAX];
    (void)snprintf(marker, sizeof(marker), "%s/command-tab.json", dir);
    (void)snprintf(lock_path, sizeof(lock_path), "%s/command-tab.json.lock", dir);
    (void)snprintf(record, sizeof(record), "%s/restored.log", dir);

    const uint32_t self_pid = (uint32_t)getpid();
    int32_t result = SM_OK;
    pid_t wd = -1;
    pid_t holder = -1;
    int ctrl_fd = -1;
    int status = 0;

    /* Case 1: SIGKILL after ACTIVATE with matching (agent_pid, watchdog_pid). */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)) {
        result = -110;
        goto cleanup;
    }
    if (getpgid(wd) != wd) {
        result = -111;
        goto cleanup;
    }
    /* SIGTERM to the watchdog must be ignored while its parent lives. */
    (void)kill(wd, SIGTERM);
    if (!sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -112;
        goto cleanup;
    }
    if (!sm_ct_test_spawn_sleep_holder(ctrl_fd, &holder)) {
        result = -113;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_write_marker_atomic(marker, self_pid, (uint32_t)wd)) {
        result = -114;
        goto cleanup;
    }
    struct stat st;
    if (stat(marker, &st) != 0 || (st.st_mode & 0777) != 0600) {
        result = -115;
        goto cleanup;
    }
    sm_ct_sleep_ms(20u);
    if (waitpid(wd, &status, WNOHANG) != 0 || access(record, F_OK) == 0) {
        result = -116;
        goto cleanup;
    }
    (void)kill(holder, SIGKILL);
    (void)sm_ct_wait_exit_bounded(holder, 2000u, &status);
    holder = -1;
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        result = -117;
        goto cleanup;
    }
    wd = -1;
    if (!sm_ct_test_file_equals(record, "restored\n")) {
        result = -118;
        goto cleanup;
    }
    if (access(marker, F_OK) == 0
        || stat(lock_path, &st) != 0 || (st.st_mode & 0777) != 0600) {
        result = -119;
        goto cleanup;
    }
    (void)unlink(record);

    /* Case 2: SIGKILL before ACTIVATE (only unrelated bytes written). */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)) {
        result = -120;
        goto cleanup;
    }
    if (!sm_ct_write_marker_atomic(marker, self_pid, (uint32_t)wd)) {
        result = -121;
        goto cleanup;
    }
    if (!sm_ct_write_all(ctrl_fd, "ping\n", 5u)) {
        result = -122;
        goto cleanup;
    }
    if (!sm_ct_test_spawn_sleep_holder(ctrl_fd, &holder)) {
        result = -123;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    (void)kill(holder, SIGKILL);
    (void)sm_ct_wait_exit_bounded(holder, 2000u, &status);
    holder = -1;
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        result = -124;
        goto cleanup;
    }
    wd = -1;
    if (access(record, F_OK) == 0) {
        result = -125;
        goto cleanup;
    }
    if (access(marker, F_OK) != 0) {
        result = -126;
        goto cleanup;
    }
    (void)unlink(marker);

    /* Case 3: Clean DISARM after ACTIVATE does not restore again. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)) {
        result = -130;
        goto cleanup;
    }
    if (!sm_ct_write_all(ctrl_fd, "ACTIVATE\nDISARM\n", 16u)) {
        result = -131;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        result = -132;
        goto cleanup;
    }
    wd = -1;
    if (access(record, F_OK) == 0) {
        result = -133;
        goto cleanup;
    }

    /* Case 4a: Newer owner's marker (different watchdog_pid) -> skip restore and unlink. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)) {
        result = -140;
        goto cleanup;
    }
    uint32_t other_wd = ((uint32_t)wd == UINT32_MAX) ? 1u : ((uint32_t)wd + 1u);
    if (!sm_ct_write_marker_atomic(marker, 99u, other_wd)) {
        result = -141;
        goto cleanup;
    }
    if (!sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -142;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        result = -143;
        goto cleanup;
    }
    wd = -1;
    if (access(record, F_OK) == 0) {
        result = -144;
        goto cleanup;
    }
    uint32_t got_agent = 0u;
    uint32_t got_wd = 0u;
    if (!sm_ct_read_marker(marker, &got_agent, &got_wd)
        || got_agent != 99u || got_wd != other_wd) {
        result = -145;
        goto cleanup;
    }

    /* Case 4b: Same watchdog_pid, different agent_pid -> skip restore and unlink. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)) {
        result = -146;
        goto cleanup;
    }
    uint32_t other_agent = (self_pid == UINT32_MAX) ? 2u : (self_pid + 1u);
    if (!sm_ct_write_marker_atomic(marker, other_agent, (uint32_t)wd)
        || !sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -147;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0
        || access(record, F_OK) == 0
        || !sm_ct_read_marker(marker, &got_agent, &got_wd)
        || got_agent != other_agent || got_wd != (uint32_t)wd) {
        result = -148;
        goto cleanup;
    }
    wd = -1;
    (void)unlink(marker);

    /* Case 4c: Missing marker (already recovered/disarmed) -> skip restore, exit 0. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_OK, &wd, &ctrl_fd)
        || !sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -149;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0
        || access(record, F_OK) == 0) {
        result = -149;
        goto cleanup;
    }
    wd = -1;

    /* Case 5: Injected failing restore retains marker and exits non-zero. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_FAIL, &wd, &ctrl_fd)) {
        result = -150;
        goto cleanup;
    }
    if (!sm_ct_write_marker_atomic(marker, self_pid, (uint32_t)wd)
        || !sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -151;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) == 0) {
        result = -152;
        goto cleanup;
    }
    wd = -1;
    if (!sm_ct_test_file_equals(record, "ffff")) {
        result = -153;
        goto cleanup;
    }
    if (access(marker, F_OK) != 0) {
        result = -154;
        goto cleanup;
    }
    (void)unlink(record);
    (void)unlink(marker);

    /* Case 6: Injected readback-off retains marker and exits non-zero. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_READBACK_OFF, &wd, &ctrl_fd)) {
        result = -160;
        goto cleanup;
    }
    if (!sm_ct_write_marker_atomic(marker, self_pid, (uint32_t)wd)
        || !sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -161;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) == 0) {
        result = -162;
        goto cleanup;
    }
    wd = -1;
    if (!sm_ct_test_file_equals(record, "rrrr")) {
        result = -163;
        goto cleanup;
    }
    if (access(marker, F_OK) != 0) {
        result = -164;
        goto cleanup;
    }
    (void)unlink(record);
    (void)unlink(marker);

    /* Case 7: Transient failure + readback-off followed by success unlinks and exits 0. */
    if (!sm_ct_test_fork_dry_watchdog(marker, record, SM_CT_DRY_FAIL_THEN_OK, &wd, &ctrl_fd)) {
        result = -170;
        goto cleanup;
    }
    if (!sm_ct_write_marker_atomic(marker, self_pid, (uint32_t)wd)
        || !sm_ct_write_all(ctrl_fd, "ACTIVATE\n", 9u)) {
        result = -171;
        goto cleanup;
    }
    sm_ct_close_fd(&ctrl_fd);
    if (!sm_ct_wait_exit_bounded(wd, 2000u, &status)
        || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        result = -172;
        goto cleanup;
    }
    wd = -1;
    if (!sm_ct_test_file_equals(record, "restored\n") || access(marker, F_OK) == 0) {
        result = -173;
        goto cleanup;
    }
    (void)unlink(record);

    /* Case 8: `sm_ct_restore_both_with` attempts both hotkeys independently and checks readback. */
    {
        uint32_t hk = 0u;
        int32_t cg_status = 0;
        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 1u; /* hotkey 1 fails */
        g_ct_test_readback_mask = 3u;
        int32_t rc = sm_ct_restore_both_with(
            sm_ct_test_mock_set, sm_ct_test_mock_is, &hk, &cg_status
        );
        if (rc != SM_ERR_FAILED || g_ct_test_set_mask != 3u
            || hk != SM_CT_SYMBOLIC_FORWARD || cg_status != 1000) {
            result = -180;
            goto cleanup;
        }

        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 0u;
        g_ct_test_readback_mask = 1u; /* hotkey 2 still reads off */
        rc = sm_ct_restore_both_with(
            sm_ct_test_mock_set, sm_ct_test_mock_is, &hk, &cg_status
        );
        if (rc != SM_RESTORE_READBACK_OFF || g_ct_test_set_mask != 3u
            || hk != SM_CT_SYMBOLIC_BACKWARD) {
            result = -181;
            goto cleanup;
        }

        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 0u;
        g_ct_test_readback_mask = 3u;
        rc = sm_ct_restore_both_with(
            sm_ct_test_mock_set, sm_ct_test_mock_is, &hk, &cg_status
        );
        if (rc != SM_OK || g_ct_test_set_mask != 3u || hk != 0u || cg_status != 0) {
            result = -182;
            goto cleanup;
        }
    }

cleanup:
    sm_ct_close_fd(&ctrl_fd);
    if (holder > 0) {
        (void)kill(holder, SIGKILL);
        (void)sm_ct_wait_exit_bounded(holder, 2000u, &status);
    }
    if (wd > 0) {
        sm_ct_reap_watchdog(wd, SM_CT_REAP_TIMEOUT_MS);
    }
    (void)unlink(record);
    (void)unlink(marker);
    (void)unlink(lock_path);
    (void)rmdir(dir);
    return result;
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

SM_TEST_HOOK int32_t spaceman_mac_test_command_tab_marker(
    const uint8_t *json,
    uint64_t json_len,
    uint32_t *out_agent_pid,
    uint32_t *out_watchdog_pid
) {
    if (out_agent_pid == NULL || out_watchdog_pid == NULL) {
        return SM_ERR_INVALID;
    }
    *out_agent_pid = 0u;
    *out_watchdog_pid = 0u;
    if (json_len > 0u && json == NULL) {
        return SM_ERR_INVALID;
    }
    return sm_ct_parse_marker_json(json, (size_t)json_len, out_agent_pid, out_watchdog_pid)
        ? SM_OK
        : SM_ERR_INVALID;
}
