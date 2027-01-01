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
            *out_tap_ready = (sm_ct_tap.tap != NULL) ? 1u : 0u;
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
    if (!sm_is_main_thread()) {
        return SM_ERR_MAIN_THREAD;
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
