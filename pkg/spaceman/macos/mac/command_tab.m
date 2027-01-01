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
#include "command_tab/command_tab_shared.h"
#include "spaceman_mac_test.h"

/* ========================================================================= */
/* 2. SkyLight symbolic hotkey disable and independent dual-hotkey restore   */
/* ========================================================================= */

static int32_t sm_ct_disable_symbolic_hotkeys(uint32_t *out_hotkey, int32_t *out_cg_status) {
    if (out_hotkey != NULL) {
        *out_hotkey = 0u;
    }
    if (out_cg_status != NULL) {
        *out_cg_status = 0;
    }
    const SmSkyLightHotKeys *fns = sm_skylight_hotkeys();
    if (fns == NULL) {
        return SM_ERR_UNAVAILABLE;
    }
    const uint32_t hotkeys[2] = { SM_SYMBOLIC_COMMAND_TAB, SM_SYMBOLIC_COMMAND_SHIFT_TAB };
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

__attribute__((visibility("hidden")))
int32_t sm_ct_restore_symbolic_hotkeys_once(
    uint32_t *out_hotkey,
    int32_t *out_cg_status
) {
    return spaceman_mac_restore_command_tab(out_hotkey, out_cg_status);
}

/* ========================================================================= */
/* 5. Independent `'SPCT'` Carbon Command-Tab / Command-Shift-Tab handler    */
/* ========================================================================= */

static EventHandlerRef g_ct_handler = NULL;
static EventHotKeyRef g_ct_refs[2] = { NULL, NULL };

__attribute__((visibility("hidden")))
void sm_ct_push_event(uint8_t sub, uint8_t arg) {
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
        return SM_EVENT_NOT_HANDLED;
    }
    if (hotkey_id.id == SM_CT_HOTKEY_ID_BACKWARD) {
        sm_ct_push_event(SM_COMMAND_TAB_SUB_BACKWARD, 0u);
    } else if (hotkey_id.id == SM_CT_HOTKEY_ID_FORWARD) {
        sm_ct_push_event(SM_COMMAND_TAB_SUB_FORWARD, 0u);
    } else {
        return SM_EVENT_NOT_HANDLED;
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
        .eventClass = SM_EVENT_CLASS_KEYB,
        .eventKind = SM_EVENT_KIND_HOTKEY_PRESSED,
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
        SM_CARBON_COMMAND,
        SM_CARBON_COMMAND | SM_CARBON_SHIFT,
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

typedef struct SmCtOps {
    bool (*is_main_thread)(void *ctx);
    uint32_t (*self_pid)(void *ctx);
    void (*drain_deferred_reaps)(void *ctx);
    int32_t (*symbolic_enabled)(void *ctx);
    int32_t (*disable_symbolic)(void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status);
    int32_t (*restore_symbolic)(void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status);
    bool (*stat_marker)(void *ctx, const char *marker_path, int *out_errno);
    int (*lock_marker)(void *ctx, const char *marker_path, bool create_parents);
    void (*unlock_marker)(void *ctx, int *lock_fd);
    bool (*read_marker)(
        void *ctx, const char *marker_path, uint32_t *out_agent_pid, uint32_t *out_watchdog_pid
    );
    bool (*write_marker)(
        void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
    );
    void (*remove_marker_of)(
        void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
    );
    void (*unlink_marker)(void *ctx, const char *marker_path);
    bool (*spawn_watchdog)(void *ctx, const char *marker_path, pid_t *out_pid, int *out_ctrl_fd);
    bool (*write_ctrl)(void *ctx, int fd, const void *data, size_t len);
    void (*close_ctrl)(void *ctx, int *fd);
    void (*reap_watchdog)(void *ctx, pid_t pid, uint32_t timeout_ms);
    bool (*hotkeys_install)(void *ctx);
    void (*hotkeys_uninstall)(void *ctx);
    bool (*tap_create_disabled)(void *ctx);
    void (*tap_destroy)(void *ctx);
    bool (*tap_is_ready)(void *ctx);
    bool emit_log;
} SmCtOps;

static bool sm_ct_live_is_main_thread(void *ctx) {
    (void)ctx;
    return sm_is_main_thread();
}

static uint32_t sm_ct_live_self_pid(void *ctx) {
    (void)ctx;
    return (uint32_t)getpid();
}

static void sm_ct_live_drain_deferred_reaps(void *ctx) {
    (void)ctx;
    sm_ct_drain_deferred_reaps();
}

static int32_t sm_ct_live_symbolic_enabled(void *ctx) {
    (void)ctx;
    return spaceman_mac_command_tab_enabled();
}

static int32_t sm_ct_live_disable_symbolic(
    void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status
) {
    (void)ctx;
    return sm_ct_disable_symbolic_hotkeys(out_hotkey, out_cg_status);
}

static int32_t sm_ct_live_restore_symbolic(
    void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status
) {
    (void)ctx;
    return sm_ct_restore_symbolic_hotkeys_once(out_hotkey, out_cg_status);
}

static bool sm_ct_live_stat_marker(void *ctx, const char *marker_path, int *out_errno) {
    (void)ctx;
    struct stat st;
    if (lstat(marker_path, &st) == 0) {
        if (out_errno != NULL) {
            *out_errno = 0;
        }
        return true;
    }
    if (out_errno != NULL) {
        *out_errno = errno;
    }
    return false;
}

static int sm_ct_live_lock_marker(void *ctx, const char *marker_path, bool create_parents) {
    (void)ctx;
    return sm_ct_lock_marker(marker_path, create_parents);
}

static void sm_ct_live_unlock_marker(void *ctx, int *lock_fd) {
    (void)ctx;
    sm_ct_unlock_marker(lock_fd);
}

static bool sm_ct_live_read_marker(
    void *ctx, const char *marker_path, uint32_t *out_agent_pid, uint32_t *out_watchdog_pid
) {
    (void)ctx;
    return sm_ct_read_marker(marker_path, out_agent_pid, out_watchdog_pid);
}

static bool sm_ct_live_write_marker(
    void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
) {
    (void)ctx;
    return sm_ct_write_marker_atomic(marker_path, agent_pid, watchdog_pid);
}

static void sm_ct_live_remove_marker_of(
    void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
) {
    (void)ctx;
    sm_ct_remove_marker_of(marker_path, agent_pid, watchdog_pid);
}

static void sm_ct_live_unlink_marker(void *ctx, const char *marker_path) {
    (void)ctx;
    (void)unlink(marker_path);
}

static bool sm_ct_live_spawn_watchdog(
    void *ctx, const char *marker_path, pid_t *out_pid, int *out_ctrl_fd
) {
    (void)ctx;
    return sm_ct_spawn_watchdog(marker_path, out_pid, out_ctrl_fd);
}

static bool sm_ct_live_write_ctrl(void *ctx, int fd, const void *data, size_t len) {
    (void)ctx;
    return sm_ct_write_all(fd, data, len);
}

static void sm_ct_live_close_ctrl(void *ctx, int *fd) {
    (void)ctx;
    sm_ct_close_fd(fd);
}

static void sm_ct_live_reap_watchdog(void *ctx, pid_t pid, uint32_t timeout_ms) {
    (void)ctx;
    sm_ct_reap_watchdog(pid, timeout_ms);
}

static bool sm_ct_live_hotkeys_install(void *ctx) {
    (void)ctx;
    return sm_ct_hotkeys_install();
}

static void sm_ct_live_hotkeys_uninstall(void *ctx) {
    (void)ctx;
    sm_ct_hotkeys_uninstall();
}

static bool sm_ct_live_tap_create_disabled(void *ctx) {
    (void)ctx;
    return sm_ct_tap_create_disabled();
}

static void sm_ct_live_tap_destroy(void *ctx) {
    (void)ctx;
    sm_ct_tap_destroy();
}

static bool sm_ct_live_tap_is_ready(void *ctx) {
    (void)ctx;
    return sm_ct_tap.tap != NULL;
}

static const SmCtOps kSmCtLiveOps = {
    .is_main_thread = sm_ct_live_is_main_thread,
    .self_pid = sm_ct_live_self_pid,
    .drain_deferred_reaps = sm_ct_live_drain_deferred_reaps,
    .symbolic_enabled = sm_ct_live_symbolic_enabled,
    .disable_symbolic = sm_ct_live_disable_symbolic,
    .restore_symbolic = sm_ct_live_restore_symbolic,
    .stat_marker = sm_ct_live_stat_marker,
    .lock_marker = sm_ct_live_lock_marker,
    .unlock_marker = sm_ct_live_unlock_marker,
    .read_marker = sm_ct_live_read_marker,
    .write_marker = sm_ct_live_write_marker,
    .remove_marker_of = sm_ct_live_remove_marker_of,
    .unlink_marker = sm_ct_live_unlink_marker,
    .spawn_watchdog = sm_ct_live_spawn_watchdog,
    .write_ctrl = sm_ct_live_write_ctrl,
    .close_ctrl = sm_ct_live_close_ctrl,
    .reap_watchdog = sm_ct_live_reap_watchdog,
    .hotkeys_install = sm_ct_live_hotkeys_install,
    .hotkeys_uninstall = sm_ct_live_hotkeys_uninstall,
    .tap_create_disabled = sm_ct_live_tap_create_disabled,
    .tap_destroy = sm_ct_live_tap_destroy,
    .tap_is_ready = sm_ct_live_tap_is_ready,
    .emit_log = true,
};

static void sm_ct_guard_reset(SmCtGuardState *guard) {
    guard->armed = false;
    guard->symbolic_off = false;
    guard->watchdog_reaped = false;
    guard->ctrl_fd = -1;
    guard->watchdog_pid = -1;
    guard->marker_path[0] = '\0';
}

static bool sm_ct_holds_own_marker_with(
    const SmCtOps *ops, void *ctx, const char *marker_path
) {
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;
    return ops->read_marker(ctx, marker_path, &agent_pid, &watchdog_pid)
        && agent_pid == ops->self_pid(ctx);
}

static int32_t sm_ct_release_watchdog_and_symbolic_with(
    const SmCtOps *ops,
    void *ctx,
    bool symbolic_off,
    const char *marker_path,
    pid_t watchdog_pid,
    bool watchdog_reaped,
    int *ctrl_fd
) {
    int32_t restore_rc = SM_OK;
    if (symbolic_off) {
        uint32_t self_pid = ops->self_pid(ctx);
        uint32_t hk = 0u;
        int32_t cg_status = 0;
        int lock_fd = ops->lock_marker(ctx, marker_path, false);
        if (lock_fd < 0) {
            int stat_err = 0;
            if (!ops->stat_marker(ctx, marker_path, &stat_err) && stat_err == ENOENT) {
                /* Parent directory or marker vanished; still try to restore
                 * both symbolic hotkeys without touching any marker file. */
                restore_rc = ops->restore_symbolic(ctx, &hk, &cg_status);
            } else {
                restore_rc = SM_ERR_FAILED;
            }
        } else {
            uint32_t marker_agent = 0u;
            uint32_t marker_watchdog = 0u;
            bool readable = ops->read_marker(ctx, marker_path, &marker_agent, &marker_watchdog);
            bool superseded = readable
                && (marker_agent != self_pid
                    || (watchdog_pid > 0 && marker_watchdog != (uint32_t)watchdog_pid));
            if (superseded) {
                /* A newer agent owns the marker; leave its hotkeys and marker alone. */
                restore_rc = SM_OK;
            } else {
                restore_rc = ops->restore_symbolic(ctx, &hk, &cg_status);
                if (restore_rc == SM_OK && watchdog_pid > 0) {
                    ops->remove_marker_of(ctx, marker_path, self_pid, (uint32_t)watchdog_pid);
                }
            }
            ops->unlock_marker(ctx, &lock_fd);
        }

        if (restore_rc == SM_OK) {
            if (ctrl_fd != NULL && *ctrl_fd >= 0) {
                static const char kDisarm[] = "DISARM\n";
                (void)ops->write_ctrl(ctx, *ctrl_fd, kDisarm, sizeof(kDisarm) - 1u);
            }
        } else if (restore_rc == SM_RESTORE_READBACK_OFF) {
            /* Leave the marker and omit DISARM so the watchdog retries restore
             * as soon as its control pipe closes below. */
            if (ops->emit_log) {
                sm_log("command tab: native Command-Tab still reads as off after restore (hotkey %u); keeping marker for retry",
                       (unsigned int)hk);
            }
        } else {
            /* Leave the marker and omit DISARM so the watchdog retries restore
             * as soon as its control pipe closes below. */
            if (ops->emit_log) {
                sm_log("command tab: could not turn native Command-Tab back on (hotkey %u, status %d)",
                       (unsigned int)hk, (int)cg_status);
            }
        }
    } else if (ctrl_fd != NULL && *ctrl_fd >= 0) {
        static const char kDisarm[] = "DISARM\n";
        (void)ops->write_ctrl(ctx, *ctrl_fd, kDisarm, sizeof(kDisarm) - 1u);
    }

    ops->close_ctrl(ctx, ctrl_fd);
    if (watchdog_pid > 0 && !watchdog_reaped) {
        uint32_t wait_ms = (restore_rc == SM_OK)
            ? (uint32_t)SM_CT_REAP_TIMEOUT_MS
            : (uint32_t)SM_CT_REAP_RESTORE_MS;
        ops->reap_watchdog(ctx, watchdog_pid, wait_ms);
    }
    return restore_rc;
}

static int32_t sm_ct_arm_with(
    const SmCtOps *ops,
    void *ctx,
    SmCtGuardState *guard,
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
    if (!ops->is_main_thread(ctx)) {
        return SM_ERR_MAIN_THREAD;
    }
    ops->drain_deferred_reaps(ctx);
    char marker_cstr[PATH_MAX];
    if (!sm_ct_copy_file_path(marker_path, marker_path_len, marker_cstr)) {
        return SM_ERR_INVALID;
    }
    if (guard->armed) {
        if (out_watchdog_pid != NULL && guard->watchdog_pid > 0) {
            *out_watchdog_pid = (uint32_t)guard->watchdog_pid;
        }
        if (out_tap_ready != NULL) {
            *out_tap_ready = ops->tap_is_ready(ctx) ? 1u : 0u;
        }
        return SM_COMMAND_TAB_ARMED;
    }

    /* Respect already-off (e.g. AltTab) before spawning any watchdog. */
    int32_t enabled = ops->symbolic_enabled(ctx);
    if (enabled < 0) {
        return SM_ERR_UNAVAILABLE;
    }
    bool own_marker = sm_ct_holds_own_marker_with(ops, ctx, marker_cstr);
    if (enabled == 0 && !own_marker) {
        return SM_COMMAND_TAB_ALREADY_DISABLED;
    }

    /* Spawn and wait for `ready\n` outside the marker lock (never hold `flock`
     * across `poll` or pipe waits). */
    pid_t wd_pid = -1;
    int ctrl_fd = -1;
    if (!ops->spawn_watchdog(ctx, marker_cstr, &wd_pid, &ctrl_fd)) {
        return SM_ERR_FAILED;
    }

    /* Serialize marker check + write + ACTIVATE + symbolic disable against any
     * retiring watchdog or startup recovery. */
    int lock_fd = ops->lock_marker(ctx, marker_cstr, true);
    if (lock_fd < 0) {
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, false, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_ERR_FAILED;
    }

    /* Re-check after the watchdog finished starting in case another app turned
     * native Command-Tab off during the handshake. */
    enabled = ops->symbolic_enabled(ctx);
    own_marker = sm_ct_holds_own_marker_with(ops, ctx, marker_cstr);
    if (enabled < 0) {
        ops->unlock_marker(ctx, &lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, false, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_ERR_UNAVAILABLE;
    }
    if (enabled == 0 && !own_marker) {
        ops->unlock_marker(ctx, &lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, false, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_COMMAND_TAB_ALREADY_DISABLED;
    }

    uint32_t agent_pid = ops->self_pid(ctx);
    uint32_t watchdog_u32 = (uint32_t)wd_pid;
    if (!ops->write_marker(ctx, marker_cstr, agent_pid, watchdog_u32)) {
        ops->unlock_marker(ctx, &lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, false, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_ERR_FAILED;
    }

    /* Arm the watchdog BEFORE disabling symbolic hotkeys: buffered bytes in the
     * pipe outlive this process even on an immediate SIGKILL. */
    static const char kActivate[] = "ACTIVATE\n";
    if (!ops->write_ctrl(ctx, ctrl_fd, kActivate, sizeof(kActivate) - 1u)) {
        ops->remove_marker_of(ctx, marker_cstr, agent_pid, watchdog_u32);
        ops->unlock_marker(ctx, &lock_fd);
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, false, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_ERR_FAILED;
    }

    uint32_t failed_hk = 0u;
    int32_t cg_status = 0;
    int32_t disable_rc = ops->disable_symbolic(ctx, &failed_hk, &cg_status);
    ops->unlock_marker(ctx, &lock_fd);
    if (disable_rc != SM_OK) {
        /* Always restore both in case hotkey 1 turned off before hotkey 2 failed. */
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, true, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return disable_rc;
    }

    /* Register `'SPCT'` ONLY after symbolic hotkeys are disabled. */
    if (!ops->hotkeys_install(ctx)) {
        (void)sm_ct_release_watchdog_and_symbolic_with(
            ops, ctx, true, marker_cstr, wd_pid, false, &ctrl_fd
        );
        return SM_ERR_FAILED;
    }

    /* Create the scoped HID tap disabled; matches oracle where a missing tap
     * is logged while Carbon Command-Tab remains armed. */
    bool tap_ready = ops->tap_create_disabled(ctx);
    if (!tap_ready && ops->emit_log) {
        sm_log("command tab: switcher keys unavailable (Accessibility required)");
    }

    guard->armed = true;
    guard->symbolic_off = true;
    guard->watchdog_reaped = false;
    guard->ctrl_fd = ctrl_fd;
    guard->watchdog_pid = wd_pid;
    memcpy(guard->marker_path, marker_cstr, strlen(marker_cstr) + 1u);

    if (out_watchdog_pid != NULL) {
        *out_watchdog_pid = watchdog_u32;
    }
    if (out_tap_ready != NULL) {
        *out_tap_ready = tap_ready ? 1u : 0u;
    }
    return SM_COMMAND_TAB_ARMED;
}

static int32_t sm_ct_disarm_with(const SmCtOps *ops, void *ctx, SmCtGuardState *guard) {
    if (!ops->is_main_thread(ctx)) {
        return SM_ERR_MAIN_THREAD;
    }
    ops->drain_deferred_reaps(ctx);
    /* Teardown order matches oracle: tap -> Carbon `'SPCT'` -> symbolic guard. */
    ops->tap_destroy(ctx);
    ops->hotkeys_uninstall(ctx);
    if (!guard->armed) {
        return SM_OK;
    }
    bool symbolic_off = guard->symbolic_off;
    bool reaped = guard->watchdog_reaped;
    pid_t wd_pid = guard->watchdog_pid;
    int ctrl_fd = guard->ctrl_fd;
    char marker_cstr[PATH_MAX];
    memcpy(marker_cstr, guard->marker_path, sizeof(marker_cstr));
    sm_ct_guard_reset(guard);

    return sm_ct_release_watchdog_and_symbolic_with(
        ops, ctx, symbolic_off, marker_cstr, wd_pid, reaped, &ctrl_fd
    );
}

int32_t spaceman_mac_command_tab_arm(
    const uint8_t *marker_path,
    uint64_t marker_path_len,
    uint32_t *out_watchdog_pid,
    uint8_t *out_tap_ready
) {
    return sm_ct_arm_with(
        &kSmCtLiveOps, NULL, &g_ct_guard,
        marker_path, marker_path_len, out_watchdog_pid, out_tap_ready
    );
}

int32_t spaceman_mac_command_tab_disarm(void) {
    return sm_ct_disarm_with(&kSmCtLiveOps, NULL, &g_ct_guard);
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
        bool was_enabled = atomic_exchange_explicit(&sm_ct_tap.enabled, false, memory_order_acq_rel);
        sm_ct_tap.command_held = false;
        if (sm_ct_tap.tap != NULL && (was_enabled || CGEventTapIsEnabled(sm_ct_tap.tap))) {
            CGEventTapEnable(sm_ct_tap.tap, false);
        }
        return SM_OK;
    }
    if (!g_ct_guard.armed) {
        atomic_store_explicit(&sm_ct_tap.enabled, false, memory_order_release);
        sm_ct_tap.command_held = false;
        return SM_ERR_UNAVAILABLE;
    }
    if ((sm_ct_tap.tap == NULL || sm_ct_tap.source == NULL) && !sm_ct_tap_create_disabled()) {
        atomic_store_explicit(&sm_ct_tap.enabled, false, memory_order_release);
        sm_ct_tap.command_held = false;
        return SM_ERR_PERMISSION;
    }
    if (atomic_load_explicit(&sm_ct_tap.enabled, memory_order_acquire)
        && CGEventTapIsEnabled(sm_ct_tap.tap)) {
        return SM_OK;
    }
    sm_ct_refresh_letters();
    sm_ct_tap.command_held = true;
    atomic_store_explicit(&sm_ct_tap.enabled, true, memory_order_release);
    CGEventTapEnable(sm_ct_tap.tap, true);
    if (!CGEventTapIsEnabled(sm_ct_tap.tap)) {
        atomic_store_explicit(&sm_ct_tap.enabled, false, memory_order_release);
        sm_ct_tap.command_held = false;
        return SM_ERR_FAILED;
    }
    return SM_OK;
}

static int32_t sm_ct_recover_with(
    const SmCtOps *ops,
    void *ctx,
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
    if (!ops->is_main_thread(ctx)) {
        return SM_ERR_MAIN_THREAD;
    }
    char marker_cstr[PATH_MAX];
    if (!sm_ct_copy_file_path(marker_path, marker_path_len, marker_cstr)) {
        return SM_ERR_INVALID;
    }
    /* Avoid creating a sibling lockfile when no marker exists at all. */
    int stat_err = 0;
    if (!ops->stat_marker(ctx, marker_cstr, &stat_err)) {
        if (stat_err == ENOENT) {
            return SM_OK;
        }
        return SM_ERR_FAILED;
    }
    int lock_fd = ops->lock_marker(ctx, marker_cstr, false);
    if (lock_fd < 0) {
        return SM_ERR_FAILED;
    }
    stat_err = 0;
    if (!ops->stat_marker(ctx, marker_cstr, &stat_err)) {
        ops->unlock_marker(ctx, &lock_fd);
        return (stat_err == ENOENT) ? SM_OK : SM_ERR_FAILED;
    }
    if (out_had_marker != NULL) {
        *out_had_marker = 1u;
    }
    uint32_t agent_pid = 0u;
    uint32_t watchdog_pid = 0u;
    if (ops->read_marker(ctx, marker_cstr, &agent_pid, &watchdog_pid)) {
        if (out_readable != NULL) {
            *out_readable = 1u;
        }
        if (out_agent_pid != NULL) {
            *out_agent_pid = agent_pid;
        }
    }
    int32_t rc = ops->restore_symbolic(ctx, out_hotkey, out_cg_error);
    if (rc == SM_OK) {
        ops->unlink_marker(ctx, marker_cstr);
    }
    ops->unlock_marker(ctx, &lock_fd);
    return rc;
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
    return sm_ct_recover_with(
        &kSmCtLiveOps, NULL,
        marker_path, marker_path_len,
        out_had_marker, out_readable, out_agent_pid, out_hotkey, out_cg_error
    );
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
/* 8. Pure lifecycle test hook (zero SkyLight/Carbon/watchdog/tap/file I/O)  */
/* ========================================================================= */

typedef struct SmCtTestMock {
    bool is_main;
    uint32_t self_pid;
    pid_t next_wd_pid;
    int32_t enabled_seq[4];
    size_t enabled_len;
    size_t enabled_calls;
    int32_t disable_rc;
    int32_t restore_rc;
    uint32_t restore_hotkey;
    int32_t restore_cg_status;
    bool fail_spawn;
    bool fail_lock;
    bool fail_write_marker;
    bool fail_activate;
    bool fail_hotkeys_install;
    bool fail_tap_create;
    bool vanish_on_second_stat;
    int stat_fail_errno;
    size_t stat_calls;
    bool marker_exists;
    bool marker_readable;
    uint32_t marker_agent;
    uint32_t marker_watchdog;
    int lock_depth;
    bool ctrl_open;
    bool tap_ready;
    pid_t last_reap_pid;
    uint32_t last_reap_ms;
    char trace[64];
    size_t trace_len;
    bool trace_overflow;
} SmCtTestMock;

static void sm_ct_test_record(SmCtTestMock *m, char ch) {
    if (m->trace_len + 1u >= sizeof(m->trace)) {
        m->trace_overflow = true;
        return;
    }
    m->trace[m->trace_len++] = ch;
    m->trace[m->trace_len] = '\0';
}

static void sm_ct_test_clear_trace(SmCtTestMock *m) {
    m->trace_len = 0u;
    m->trace[0] = '\0';
    m->trace_overflow = false;
}

static bool sm_ct_test_trace_eq(const SmCtTestMock *m, const char *expected) {
    return !m->trace_overflow && strcmp(m->trace, expected) == 0;
}

static void sm_ct_test_reset(SmCtTestMock *m, SmCtGuardState *g) {
    memset(m, 0, sizeof(*m));
    m->is_main = true;
    m->self_pid = 1001u;
    m->next_wd_pid = 5001;
    m->enabled_seq[0] = 1;
    m->enabled_seq[1] = 1;
    m->enabled_len = 2u;
    m->disable_rc = SM_OK;
    m->restore_rc = SM_OK;
    memset(g, 0, sizeof(*g));
    sm_ct_guard_reset(g);
}

static bool sm_ct_test_is_main_thread(void *ctx) {
    return ((const SmCtTestMock *)ctx)->is_main;
}

static uint32_t sm_ct_test_self_pid(void *ctx) {
    return ((const SmCtTestMock *)ctx)->self_pid;
}

static void sm_ct_test_drain_deferred_reaps(void *ctx) {
    (void)ctx;
}

static int32_t sm_ct_test_symbolic_enabled(void *ctx) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'E');
    if (m->enabled_len == 0u) {
        m->enabled_calls += 1u;
        return 0;
    }
    size_t idx = (m->enabled_calls < m->enabled_len) ? m->enabled_calls : (m->enabled_len - 1u);
    m->enabled_calls += 1u;
    return m->enabled_seq[idx];
}

static int32_t sm_ct_test_disable_symbolic(
    void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status
) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'D');
    if (out_hotkey != NULL) {
        *out_hotkey = (m->disable_rc == SM_OK) ? 0u : SM_SYMBOLIC_COMMAND_SHIFT_TAB;
    }
    if (out_cg_status != NULL) {
        *out_cg_status = (m->disable_rc == SM_OK) ? 0 : 1000;
    }
    return m->disable_rc;
}

static int32_t sm_ct_test_restore_symbolic(
    void *ctx, uint32_t *out_hotkey, int32_t *out_cg_status
) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'O');
    if (out_hotkey != NULL) {
        *out_hotkey = m->restore_hotkey;
    }
    if (out_cg_status != NULL) {
        *out_cg_status = m->restore_cg_status;
    }
    return m->restore_rc;
}

static bool sm_ct_test_stat_marker(void *ctx, const char *marker_path, int *out_errno) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    size_t call = m->stat_calls++;
    if (m->vanish_on_second_stat && call >= 1u) {
        m->marker_exists = false;
        if (out_errno != NULL) {
            *out_errno = ENOENT;
        }
        return false;
    }
    if (m->stat_fail_errno != 0) {
        if (out_errno != NULL) {
            *out_errno = m->stat_fail_errno;
        }
        return false;
    }
    if (m->marker_exists) {
        if (out_errno != NULL) {
            *out_errno = 0;
        }
        return true;
    }
    if (out_errno != NULL) {
        *out_errno = ENOENT;
    }
    return false;
}

static int sm_ct_test_lock_marker(void *ctx, const char *marker_path, bool create_parents) {
    (void)marker_path;
    (void)create_parents;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'L');
    if (m->fail_lock) {
        return -1;
    }
    m->lock_depth += 1;
    return 20;
}

static void sm_ct_test_unlock_marker(void *ctx, int *lock_fd) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    if (lock_fd != NULL && *lock_fd >= 0) {
        *lock_fd = -1;
        m->lock_depth -= 1;
        sm_ct_test_record(m, 'U');
    }
}

static bool sm_ct_test_read_marker(
    void *ctx, const char *marker_path, uint32_t *out_agent_pid, uint32_t *out_watchdog_pid
) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'R');
    if (!m->marker_exists || !m->marker_readable) {
        return false;
    }
    if (out_agent_pid != NULL) {
        *out_agent_pid = m->marker_agent;
    }
    if (out_watchdog_pid != NULL) {
        *out_watchdog_pid = m->marker_watchdog;
    }
    return true;
}

static bool sm_ct_test_write_marker(
    void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'W');
    if (m->fail_write_marker) {
        return false;
    }
    m->marker_exists = true;
    m->marker_readable = true;
    m->marker_agent = agent_pid;
    m->marker_watchdog = watchdog_pid;
    return true;
}

static void sm_ct_test_remove_marker_of(
    void *ctx, const char *marker_path, uint32_t agent_pid, uint32_t watchdog_pid
) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'X');
    if (m->marker_exists
        && m->marker_readable
        && m->marker_agent == agent_pid
        && m->marker_watchdog == watchdog_pid) {
        m->marker_exists = false;
    }
}

static void sm_ct_test_unlink_marker(void *ctx, const char *marker_path) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'K');
    m->marker_exists = false;
}

static bool sm_ct_test_spawn_watchdog(
    void *ctx, const char *marker_path, pid_t *out_pid, int *out_ctrl_fd
) {
    (void)marker_path;
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'S');
    if (m->fail_spawn) {
        return false;
    }
    *out_pid = m->next_wd_pid++;
    *out_ctrl_fd = 10;
    m->ctrl_open = true;
    return true;
}

static bool sm_ct_test_write_ctrl(void *ctx, int fd, const void *data, size_t len) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    if (fd < 0 || !m->ctrl_open) {
        sm_ct_test_record(m, '?');
        return false;
    }
    if (len == 9u && memcmp(data, "ACTIVATE\n", 9u) == 0) {
        sm_ct_test_record(m, 'A');
        return !m->fail_activate;
    }
    if (len == 7u && memcmp(data, "DISARM\n", 7u) == 0) {
        sm_ct_test_record(m, 'Q');
        return true;
    }
    sm_ct_test_record(m, '?');
    return false;
}

static void sm_ct_test_close_ctrl(void *ctx, int *fd) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    if (fd != NULL && *fd >= 0) {
        *fd = -1;
        m->ctrl_open = false;
        sm_ct_test_record(m, 'C');
    }
}

static void sm_ct_test_reap_watchdog(void *ctx, pid_t pid, uint32_t timeout_ms) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'P');
    m->last_reap_pid = pid;
    m->last_reap_ms = timeout_ms;
}

static bool sm_ct_test_hotkeys_install(void *ctx) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'H');
    return !m->fail_hotkeys_install;
}

static void sm_ct_test_hotkeys_uninstall(void *ctx) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'h');
}

static bool sm_ct_test_tap_create_disabled(void *ctx) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 'T');
    if (m->fail_tap_create) {
        return false;
    }
    m->tap_ready = true;
    return true;
}

static void sm_ct_test_tap_destroy(void *ctx) {
    SmCtTestMock *m = (SmCtTestMock *)ctx;
    sm_ct_test_record(m, 't');
    m->tap_ready = false;
}

static bool sm_ct_test_tap_is_ready(void *ctx) {
    return ((const SmCtTestMock *)ctx)->tap_ready;
}

SM_TEST_HOOK int32_t spaceman_mac_test_command_tab_lifecycle(void) {
    static const SmCtOps kOps = {
        .is_main_thread = sm_ct_test_is_main_thread,
        .self_pid = sm_ct_test_self_pid,
        .drain_deferred_reaps = sm_ct_test_drain_deferred_reaps,
        .symbolic_enabled = sm_ct_test_symbolic_enabled,
        .disable_symbolic = sm_ct_test_disable_symbolic,
        .restore_symbolic = sm_ct_test_restore_symbolic,
        .stat_marker = sm_ct_test_stat_marker,
        .lock_marker = sm_ct_test_lock_marker,
        .unlock_marker = sm_ct_test_unlock_marker,
        .read_marker = sm_ct_test_read_marker,
        .write_marker = sm_ct_test_write_marker,
        .remove_marker_of = sm_ct_test_remove_marker_of,
        .unlink_marker = sm_ct_test_unlink_marker,
        .spawn_watchdog = sm_ct_test_spawn_watchdog,
        .write_ctrl = sm_ct_test_write_ctrl,
        .close_ctrl = sm_ct_test_close_ctrl,
        .reap_watchdog = sm_ct_test_reap_watchdog,
        .hotkeys_install = sm_ct_test_hotkeys_install,
        .hotkeys_uninstall = sm_ct_test_hotkeys_uninstall,
        .tap_create_disabled = sm_ct_test_tap_create_disabled,
        .tap_destroy = sm_ct_test_tap_destroy,
        .tap_is_ready = sm_ct_test_tap_is_ready,
        .emit_log = false,
    };
    static const uint8_t kPath[] = "/nonexistent/command-tab.json";
    const uint64_t kPathLen = (uint64_t)(sizeof(kPath) - 1u);

    SmCtTestMock m;
    SmCtGuardState g;
    memset(&g, 0, sizeof(g));
    uint32_t wd = 0u;
    uint8_t tap = 0u;
    uint8_t had = 0u;
    uint8_t readable = 0u;
    uint32_t agent = 0u;
    uint32_t hk = 0u;
    int32_t cg_err = 0;

    /* 1. Main-thread guard on arm, disarm, and recover. */
    sm_ct_test_reset(&m, &g);
    m.is_main = false;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_MAIN_THREAD
        || sm_ct_disarm_with(&kOps, &m, &g) != SM_ERR_MAIN_THREAD
        || sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_ERR_MAIN_THREAD
        || !sm_ct_test_trace_eq(&m, "")) {
        return 1;
    }

    /* 2. Normal arm -> idempotent re-arm -> disarm -> idle disarm ordering. */
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED
        || wd != 5001u || tap != 1u || !g.armed || !m.ctrl_open || !m.marker_exists
        || m.lock_depth != 0 || !sm_ct_test_trace_eq(&m, "ERSLERWADUHT")) {
        return 2;
    }
    sm_ct_test_clear_trace(&m);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED
        || wd != 5001u || tap != 1u || !sm_ct_test_trace_eq(&m, "")) {
        return 2;
    }
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || m.last_reap_pid != 5001 || m.last_reap_ms != (uint32_t)SM_CT_REAP_TIMEOUT_MS
        || !sm_ct_test_trace_eq(&m, "thLROXUQCP")) {
        return 2;
    }
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK || !sm_ct_test_trace_eq(&m, "th")) {
        return 2;
    }

    /* 3. Already-disabled (no own marker) and unavailable symbolic hotkeys. */
    sm_ct_test_reset(&m, &g);
    m.enabled_seq[0] = 0;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ALREADY_DISABLED
        || g.armed || m.marker_exists || !sm_ct_test_trace_eq(&m, "ER")) {
        return 3;
    }
    sm_ct_test_reset(&m, &g);
    m.enabled_seq[0] = -1;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_UNAVAILABLE
        || g.armed || !sm_ct_test_trace_eq(&m, "E")) {
        return 3;
    }

    /* 4. Already-disabled while holding own marker still arms. */
    sm_ct_test_reset(&m, &g);
    m.enabled_seq[0] = 0;
    m.enabled_seq[1] = 0;
    m.marker_exists = true;
    m.marker_readable = true;
    m.marker_agent = 1001u;
    m.marker_watchdog = 4999u;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED
        || !g.armed || m.marker_watchdog != 5001u
        || !sm_ct_test_trace_eq(&m, "ERSLERWADUHT")) {
        return 4;
    }

    /* 5. Watchdog-spawn failure. */
    sm_ct_test_reset(&m, &g);
    m.fail_spawn = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERS")) {
        return 5;
    }

    /* 6. Marker-lock failure on arm releases spawned watchdog. */
    sm_ct_test_reset(&m, &g);
    m.fail_lock = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.ctrl_open || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLQCP")) {
        return 6;
    }

    /* 7. Post-spawn re-check unavailable. */
    sm_ct_test_reset(&m, &g);
    m.enabled_seq[0] = 1;
    m.enabled_seq[1] = -1;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_UNAVAILABLE
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLERUQCP")) {
        return 7;
    }

    /* 8. Post-spawn re-check turned off by another app. */
    sm_ct_test_reset(&m, &g);
    m.enabled_seq[0] = 1;
    m.enabled_seq[1] = 0;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ALREADY_DISABLED
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLERUQCP")) {
        return 8;
    }

    /* 9. Marker-write failure rollback. */
    sm_ct_test_reset(&m, &g);
    m.fail_write_marker = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLERWUQCP")) {
        return 9;
    }

    /* 10. ACTIVATE write failure removes own marker and releases watchdog. */
    sm_ct_test_reset(&m, &g);
    m.fail_activate = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLERWAXUQCP")) {
        return 10;
    }

    /* 11. Symbolic hotkey-disable failure restores both, removes marker, disarms watchdog. */
    sm_ct_test_reset(&m, &g);
    m.disable_rc = SM_ERR_FAILED;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || m.last_reap_ms != (uint32_t)SM_CT_REAP_TIMEOUT_MS
        || !sm_ct_test_trace_eq(&m, "ERSLERWADULROXUQCP")) {
        return 11;
    }

    /* 12. Carbon 'SPCT' hotkey-install failure rolls back symbolic hotkeys and marker. */
    sm_ct_test_reset(&m, &g);
    m.fail_hotkeys_install = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_ERR_FAILED
        || g.armed || m.ctrl_open || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "ERSLERWADUHLROXUQCP")) {
        return 12;
    }

    /* 13. Scoped HID tap-create failure keeps Carbon Command-Tab armed (oracle parity). */
    sm_ct_test_reset(&m, &g);
    m.fail_tap_create = true;
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED
        || !g.armed || tap != 0u || wd != 5001u
        || !sm_ct_test_trace_eq(&m, "ERSLERWADUHT")) {
        return 13;
    }
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED
        || tap != 0u) {
        return 13;
    }
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK
        || g.armed || !sm_ct_test_trace_eq(&m, "thLROXUQCP")) {
        return 13;
    }

    /* 14. Superseded marker (newer agent, and same agent / newer watchdog). */
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED) {
        return 14;
    }
    m.marker_agent = 2002u;
    m.marker_watchdog = 6001u;
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK
        || !m.marker_exists || m.marker_agent != 2002u || m.marker_watchdog != 6001u
        || m.ctrl_open || m.lock_depth != 0
        || m.last_reap_ms != (uint32_t)SM_CT_REAP_TIMEOUT_MS
        || !sm_ct_test_trace_eq(&m, "thLRUQCP")) {
        return 14;
    }
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED) {
        return 14;
    }
    m.marker_agent = 1001u;
    m.marker_watchdog = 6002u;
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK
        || !m.marker_exists || m.marker_watchdog != 6002u
        || !sm_ct_test_trace_eq(&m, "thLRUQCP")) {
        return 14;
    }

    /* 15. Restore readback-off keeps marker and omits DISARM; lock-fail ENOENT vs EACCES. */
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED) {
        return 15;
    }
    m.restore_rc = SM_RESTORE_READBACK_OFF;
    m.restore_hotkey = SM_SYMBOLIC_COMMAND_TAB;
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_RESTORE_READBACK_OFF
        || !m.marker_exists || m.ctrl_open || m.lock_depth != 0
        || m.last_reap_ms != (uint32_t)SM_CT_REAP_RESTORE_MS
        || !sm_ct_test_trace_eq(&m, "thLROUCP")) {
        return 15;
    }
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED) {
        return 15;
    }
    m.fail_lock = true;
    m.marker_exists = false;
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_OK
        || m.ctrl_open || !sm_ct_test_trace_eq(&m, "thLOQCP")) {
        return 15;
    }
    sm_ct_test_reset(&m, &g);
    if (sm_ct_arm_with(&kOps, &m, &g, kPath, kPathLen, &wd, &tap) != SM_COMMAND_TAB_ARMED) {
        return 15;
    }
    m.fail_lock = true;
    m.stat_fail_errno = EACCES;
    sm_ct_test_clear_trace(&m);
    if (sm_ct_disarm_with(&kOps, &m, &g) != SM_ERR_FAILED
        || m.ctrl_open || m.last_reap_ms != (uint32_t)SM_CT_REAP_RESTORE_MS
        || !sm_ct_test_trace_eq(&m, "thLCP")) {
        return 15;
    }

    /* 16. Recover: missing, stale readable, stale unreadable, readback-off, vanished. */
    sm_ct_test_reset(&m, &g);
    if (sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_OK
        || had != 0u || readable != 0u || agent != 0u
        || !sm_ct_test_trace_eq(&m, "")) {
        return 16;
    }
    sm_ct_test_reset(&m, &g);
    m.marker_exists = true;
    m.marker_readable = true;
    m.marker_agent = 7777u;
    m.marker_watchdog = 8888u;
    if (sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_OK
        || had != 1u || readable != 1u || agent != 7777u
        || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "LROKU")) {
        return 16;
    }
    sm_ct_test_reset(&m, &g);
    m.marker_exists = true;
    m.marker_readable = false;
    if (sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_OK
        || had != 1u || readable != 0u || agent != 0u
        || m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "LROKU")) {
        return 16;
    }
    sm_ct_test_reset(&m, &g);
    m.marker_exists = true;
    m.marker_readable = true;
    m.marker_agent = 7777u;
    m.marker_watchdog = 8888u;
    m.restore_rc = SM_RESTORE_READBACK_OFF;
    m.restore_hotkey = SM_SYMBOLIC_COMMAND_SHIFT_TAB;
    if (sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_RESTORE_READBACK_OFF
        || had != 1u || readable != 1u || agent != 7777u
        || hk != SM_SYMBOLIC_COMMAND_SHIFT_TAB || cg_err != 0
        || !m.marker_exists || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "LROU")) {
        return 16;
    }
    sm_ct_test_reset(&m, &g);
    m.marker_exists = true;
    m.vanish_on_second_stat = true;
    if (sm_ct_recover_with(&kOps, &m, kPath, kPathLen, &had, &readable, &agent, &hk, &cg_err)
            != SM_OK
        || had != 0u || m.lock_depth != 0
        || !sm_ct_test_trace_eq(&m, "LU")) {
        return 16;
    }

    return 0;
}
