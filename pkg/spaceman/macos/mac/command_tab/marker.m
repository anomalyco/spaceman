/* Low-level POSIX I/O, path validation, and mode-0600 `command-tab.json` marker
 * locking/parsing, plus its hidden test hook.
 */
#include "command_tab/command_tab_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 1. Low-level POSIX I/O, path validation, and `command-tab.json` marker    */
/* ========================================================================= */


/* Copies and validates an absolute UTF-8 file path into `out` (size `PATH_MAX`).
 * Leaves `SM_CT_MARKER_SUFFIX_ROOM` bytes so atomic temp siblings always fit. */
__attribute__((visibility("hidden")))
bool sm_ct_copy_file_path(
    const uint8_t *path,
    uint64_t path_len,
    char out[PATH_MAX]
) {
    if (path == NULL || path_len == 0u
        || path_len >= (uint64_t)PATH_MAX - (uint64_t)SM_CT_MARKER_SUFFIX_ROOM) {
        return false;
    }
    if (path[0] != (uint8_t)'/' || path[path_len - 1u] == (uint8_t)'/') {
        return false;
    }
    if (memchr(path, '\0', (size_t)path_len) != NULL) {
        return false;
    }
    if (!sm_is_valid_utf8(path, (size_t)path_len)) {
        return false;
    }
    memcpy(out, path, (size_t)path_len);
    out[path_len] = '\0';
    return true;
}

__attribute__((visibility("hidden")))
bool sm_ct_write_all(int fd, const void *data, size_t len) {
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

__attribute__((visibility("hidden")))
void sm_ct_close_fd(int *fd) {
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

__attribute__((visibility("hidden")))
bool sm_ct_open_pipe_cloexec(int fds[2]) {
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

__attribute__((visibility("hidden")))
uint64_t sm_ct_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)ts.tv_nsec / 1000000ull;
}

__attribute__((visibility("hidden")))
void sm_ct_sleep_ms(uint32_t ms) {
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

__attribute__((visibility("hidden")))
bool sm_ct_write_marker_atomic(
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
__attribute__((visibility("hidden")))
bool sm_ct_read_marker(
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
__attribute__((visibility("hidden")))
int sm_ct_lock_marker(const char *marker_path, bool create_parents) {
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

__attribute__((visibility("hidden")))
void sm_ct_unlock_marker(int *lock_fd) {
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
__attribute__((visibility("hidden")))
void sm_ct_remove_marker_of(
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
