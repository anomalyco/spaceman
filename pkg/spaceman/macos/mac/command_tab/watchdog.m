/* `--symbolic-hotkey-watchdog` process loop, spawn, bounded ready handshake,
 * bounded reaper, and its hidden test hook.
 */
#include "command_tab/command_tab_shared.h"
#include "spaceman_mac_test.h"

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
        if (sm_skylight_hotkeys() == NULL || spaceman_mac_command_tab_enabled() < 0) {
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

__attribute__((visibility("hidden")))
void sm_ct_drain_deferred_reaps(void) {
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

__attribute__((visibility("hidden")))
void sm_ct_reap_watchdog(pid_t pid, uint32_t timeout_ms) {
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

__attribute__((visibility("hidden")))
bool sm_ct_spawn_watchdog(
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
    uint32_t bit = (hotkey == SM_SYMBOLIC_COMMAND_TAB) ? 1u
        : (hotkey == SM_SYMBOLIC_COMMAND_SHIFT_TAB) ? 2u : 0u;
    g_ct_test_set_mask |= bit;
    return ((g_ct_test_fail_mask & bit) != 0u) ? 1000 : 0;
}

static bool sm_ct_test_mock_is(uint32_t hotkey) {
    uint32_t bit = (hotkey == SM_SYMBOLIC_COMMAND_TAB) ? 1u
        : (hotkey == SM_SYMBOLIC_COMMAND_SHIFT_TAB) ? 2u : 0u;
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
 *   8. Pure `sm_restore_command_tab_with`: attempts hotkey 2 even when hotkey 1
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

    /* Case 8: `sm_restore_command_tab_with` attempts both hotkeys independently and checks readback. */
    {
        uint32_t hk = 0u;
        int32_t cg_status = 0;
        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 1u; /* hotkey 1 fails */
        g_ct_test_readback_mask = 3u;
        int32_t rc = sm_restore_command_tab_with(
            sm_ct_test_mock_set, sm_ct_test_mock_is, &hk, &cg_status
        );
        if (rc != SM_ERR_FAILED || g_ct_test_set_mask != 3u
            || hk != SM_SYMBOLIC_COMMAND_TAB || cg_status != 1000) {
            result = -180;
            goto cleanup;
        }

        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 0u;
        g_ct_test_readback_mask = 1u; /* hotkey 2 still reads off */
        rc = sm_restore_command_tab_with(
            sm_ct_test_mock_set, sm_ct_test_mock_is, &hk, &cg_status
        );
        if (rc != SM_RESTORE_READBACK_OFF || g_ct_test_set_mask != 3u
            || hk != SM_SYMBOLIC_COMMAND_SHIFT_TAB) {
            result = -181;
            goto cleanup;
        }

        g_ct_test_set_mask = 0u;
        g_ct_test_fail_mask = 0u;
        g_ct_test_readback_mask = 3u;
        rc = sm_restore_command_tab_with(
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
