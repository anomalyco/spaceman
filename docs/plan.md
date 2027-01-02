# Blood Spaceman: Oracle Map and Phased Plan

## 1. Frozen Oracle

- Source: `anomalyco/spaceman` `origin/dev` at `611e25195089729622d9d8c1c4d9174803f498a3`
  (`v0.3.11-40-g611e2519`, `Cargo.toml` version `0.3.11`).
- Linux oracle build: `spaceman` CLI builds from `611e2519` on Linux (Rust `1.100.1`) with three
  disposable `cfg(target_os = "macos")` adjustments in a temporary copy (`Cargo.toml`
  `members = []`, `src/lib.rs` `build_version()` fallback, and gating `seed_first_run_config` in
  `src/config/paths.rs` and `src/config.rs`).
- Oracle `fixtures/ghostty-tab-replacement.json` replay output SHA-256 (verified identical across
  two clean runs): `3a92386dc5cea4c2c0e33989c5d18cf0ec69df3a54332095d487ddf75d22bf06`.
- Known oracle nondeterminism: `src/reconcile.rs` computes initial `BindingState::Unresolved`
  `candidates` via `HashSet::difference`, so >1 simultaneous incoming Ghostty windows serialize in
  random hash order until a later `Complete` observation refreshes `candidates` in
  `observation.windows` order. Blood uses `std.BTreeSet` so initial `candidates` are strictly
  sorted and deterministic, while matching exact `observation.windows` order on subsequent updates.

## 2. Exact Oracle LOC (`611e2519`)

Rust lines split by `tests/` paths, `*_tests.rs`, and `#[cfg(test)]` blocks (including comments
and blanks, excluding `website/` and `.github/`):

| Bucket | Files | Prod lines | Test lines | Total lines | `#[test]` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `src/app` (runtime, backend, loop) | 257 | 32,822 | 67,789 | 100,611 | 1,190 |
| `agent` (Rune UI) | 109 | 29,852 | 13,585 | 43,437 | 359 |
| `src` pure core (25 modules) | 71 | 18,273 | 13,184 | 31,457 | 403 |
| `src/macos` + native adapters | 36 | 12,009 | 7,308 | 19,317 | 211 |
| `src/cli` + `control` + `live` + `main` | 19 | 4,354 | 3,640 | 7,994 | 68 |
| `src/updater` | 6 | 2,039 | 1,369 | 3,408 | 36 |
| `src/input_supervisor` | 6 | 1,333 | 1,339 | 2,672 | 48 |
| `tests/replay_cli.rs` + `build.rs` | 2 | 21 | 116 | 137 | 2 |
| **Total Rust** | **506** | **100,703** | **108,330** | **209,033** | **2,317** |

Non-Rust files: `native/permission_guide.m` (1,034 lines ObjC ARC), `scripts/*.sh` (13 files,
1,880 lines), `scripts/*.swift` (8 files, 1,394 lines: 7 live-gauntlet harness files + 1 icon
generator), `scripts/*.py` (1 file, 185 lines), `fixtures/` (4 files, 826 lines).

Inside `src/app` (non-test files, raw lines): `runtime` + `backend` + `input` = 27,598,
`app_loop` = 7,418, `bridge` + `worker` = 1,125.

## 3. Feature Set (`0.3.11`)

- **Tiling & identity:** stable logical slots, native-tab replacement (any app when unambiguous;
  Ghostty 3-cycle ambiguous settle window), Dwindle and Columns layouts, nested weighted
  `LayoutTree` with minimum-size fitting/regrouping, resize (drag, shrink/grow, exact
  width/height), balance, Fullscreen Layout (Monocle), inner/outer/per-edge gaps, lone-window
  width/height caps, drag-to-reorder/nest/cross-display with live preview, `move-tab` via the
  app's own `Move Tab to New Window` menu item.
- **Workspaces & displays:** 10 numbered (1-5 main, 6-10 secondary) + opt-in named A-Z, optional
  `per_display_workspaces` (7 extra pools, 106 total slots), `main`/`secondary`/UUID/name display
  assignment, `workspace_order`, `move-workspace`, `back-and-forth`, `switch-target`,
  `launch` apps per workspace with Ghost Slots, `pause_on_builtin_display`, `float_new_windows`,
  disjoint `Residency` (tiled, floating with cause + hand/rule pin, or Scratchpad), 20 built-in
  floating utility bundle IDs, ordered first-match `[[rules]]` (`float`, `pin`, `tile`, `route`
  with `windows = first|all`, `ignore`, `bundle_id`/`title`/`title_contains`).
- **Recovery, persistence & privacy:** atomic `parked-windows.json` (with corrupt-array salvage and
  mode-`0600` quarantine; non-arrays halt startup), `workspace-state.json` (validated, legacy
  `maximized` migration), mode-`0600` `window-memory.json` (6-tier recall with fuzzy title match,
  4 MiB cap, sole place titles/`AXDocument` are stored), mode-`0600` `journal.jsonl` (4 MiB
  rotation) + `spaceman doctor`, mode-`0600` `agent.log` (5 MiB rotation), bounded exit restore
  (15 s quit, 45 s restart/update), off-screen modal rescue, macOS Space round-trip snapshots,
  stale-parked recovery, sleep/lock/Mission Control guards.
- **Input & shortcuts:** Carbon global hotkeys, TIS/UCKeyTranslate layout-aware binding and
  first-run `ctrl+alt` seeding, `InputSupervisor` (Secure Input detection + IOKit holder PID,
  delivery/hold), cross-app Option-click `Option` stripping, 3/4-finger trackpad swipe + scroll
  suppression, `mouse_follows_focus`.
- **8 active Labs (all off by default) + 11 retired keys:** `scratchpad`, `activity`,
  `focus_follows_mouse`, `window_overlay`, `command_tab` (Desk Switcher + watchdog),
  `swipe_scrub`, `focus_border`, `dim_inactive_displays`.
- **Off-by-default Cargo feature:** `motion` (unwired `CameraSpring`, `MotionHistory`,
  `ScrollingDisplayBounds`, `CADisplayLink`, per-app `presenter` lanes).
- **CLI & IPC:** `config` (`path|show|get|set|reset|check`), `rules` (`list|add|remove`),
  `workspaces` (`list|assign|launch|clear`), `config-check`, `doctor [hours]`, `replay`,
  `ctl` (mode-`0600` Unix socket, 4 KiB line, 4 concurrent clients, `ok\n`/`error\n`), `open`,
  `displays`, `snapshot`, `hud`, `retile`, `watch`, `watch-window`, `run`, `spaceman://` deep
  links.
- **UI & host (`spaceman-agent`):** menu bar `NSStatusItem` (full/compact/off), Settings window
  (7 panes: General, Layout, Rules map, Workspaces, Shortcuts, Activity, Labs; 2 modal sheets;
  shortcut recorder), 4-step Setup Tour (Welcome, Setup + conflicts + native drag-tile
  Accessibility guide, Arrange with undo, Try it miniature desktop + sounds), per-display
  non-activating overlays (up to 8 displays: Workspace HUD with icons/layouts/scrub/context menu,
  Window Overlay, Focus Border/Dim, Drag Outline, Ghost Slots, `Cmd+Tab` Desk Switcher with
  `NSGlassEffectView`), headless `--scene`/`--snap` Playground.
- **Updater:** Release v1 protocol (`anoma.ly/release/spaceman/desktop/<stable|dev>.json`,
  `files/`), ETag + Range resume, SHA-256, `ditto`, pinned Developer ID `codesign` requirement
  (team `5NZ4Q7NXJ4`), atomic `renamex_np(RENAME_SWAP)`, rollout bucket `0..99`. Note:
  Blood Spaceman vendors the zero-FFI Release v1 client in `vendor/release` using `/usr/bin/curl`
  and `std.sys.Fs.exchange` (see `vendor/release/README.md`).

## 4. macOS Dependency Census

- **Public C / CF / CG / AX / Carbon / IOKit:** `AXIsProcessTrusted*`, `AXUIElement*` (including
  `CopyMultipleAttributeValues`, `SetMessagingTimeout`, `PerformAction` for `AXRaise`/`AXPress`),
  `AXValue*`, `AXObserver*`, `CGWindowListCopyWindowInfo`, `CGDisplay*` (UUID, builtin, asleep,
  online list), `CGWarpMouseCursorPosition`, `CGAssociateMouseAndMouseCursorPosition`,
  `CGEventSource*`, `CGEventTap*` (keys, option-click, swipes/scroll, switcher),
  `RegisterEventHotKey`/`UnregisterEventHotKey`/`InstallEventHandler`, `TIS*`/`UCKeyTranslate`/
  `LMGetKbdType`, `IsSecureEventInputEnabled`, `IORegistry*`, `CFRunLoop*`/`CFMachPort`/
  `CFFileDescriptor`, `proc_pidinfo`, `proc_pidpath`, `sysctlbyname`, `renamex_np`, `dup2`,
  `fsync`, `flock`, `kill(pid, 0)`.
- **Public ObjC frameworks:** AppKit (`NSApplication`, `NSStatusBar`/`NSStatusItem`/`NSMenu`,
  `NSWindow`/`NSPanel`, `NSScreen`, `NSWorkspace` + 7 notifications +
  `accessibilityDisplayShouldReduceMotion`, `NSRunningApplication`, `NSEvent`/`NSTouch`,
  `NSImage`/`NSBitmapImageRep`/`NSGraphicsContext`/`NSBezierPath`/`NSAttributedString`,
  `NSDraggingSession`, `NSSound`), Foundation (`NSBundle`, `NSFileManager`, `NSUserDefaults`,
  `NSTimer`, `NSProcessInfo`), ServiceManagement (`SMAppService`), QuartzCore (`CADisplayLink`,
  `CALayer`, `CATransaction`), CoreImage (`CIGaussianBlur` in `permission_guide.m`).
- **Private / undocumented APIs (keep isolated behind dynamic `dlopen`/`dlsym` in
  `pkg/spaceman/macos`):**
  1. `_AXUIElementGetWindow` (HIServices, optional window-ID lookup).
  2. `AXEnhancedUserInterface` (temporarily toggled off during AX frame writes).
  3. SkyLight single-window focus: `GetProcessForPID`, `_SLPSSetFrontProcessWithOptions`,
     `SLPSPostEventRecordTo` + hand-packed `CGSEventRecord` (gated to macOS 14..=27).
  4. SkyLight symbolic hotkeys (`command_tab` Lab only): `CGSSetSymbolicHotKeyEnabled`,
     `CGSIsSymbolicHotKeyEnabled` (IDs 1 and 2), strictly behind the pipe-EOF watchdog
     (`--symbolic-hotkey-watchdog`).
  5. IORegistry `IOConsoleUsers` keys `kCGSSessionSecureInputPID` and `kCGSSessionUserIDKey`.
  6. WindowServer layer heuristics (18/19 Expose, 20 Dock, 24 menu bar, 101 popup, 0/3/8 modals,
     4 click-through overlay, -1 ghost overlay), `com.apple.swipescrolldirection`,
     `com.apple.WindowManager` defaults, and AppKit `MenuCommands.loctable` for localized
     `moveTabToNewWindow:`.
- **Subprocesses:** `/usr/bin/open`, `/usr/bin/ditto`, `/usr/bin/codesign`,
  `/usr/libexec/PlistBuddy`, `/bin/sh` (relaunch helper), self `--symbolic-hotkey-watchdog`.
- **Minimum OS note:** Rust `Info.plist` sets `LSMinimumSystemVersion` `14.0`; Blood `v0.0.27`
  defaults to macOS `15.0+` arm64 (`MACOSX_DEPLOYMENT_TARGET` accepts `14.4+`).

## 5. Phased Plan (Scope & Exit Gates, No Time Estimates)

| Phase | Scope | Oracle size (prod / test) | Exit gate |
| --- | --- | --- | --- |
| **1A (done)** | Repo, frozen oracle, core spine (`geometry`, `model`, `observation`, `choices`, `workspace_id`, `spacing`, `disposition`, `defaults`, `navigation`, `deep_link`, `scratchpad`, `option_click`, `reconcile`, `json`, `replay`), `spaceman replay` CLI, differential replay harness | ~3.5k / ~3.6k | `canon-check`, `blood check`, `0` lint, 108/108 unit tests, 120/120 differential replay + fuzz + red-witness |
| **1B (done)** | Remaining zero-cap pure core: `window/{memory,fuzzy,mru,overlay}`, `layout_tree` (flat arena or owned tree + `sizing`, `fitting`, `retain`, `recall` using `std.u64.mul_wide`/`div_rem_wide`), `engine` (`edits`, `ghost`, `space_snapshot`), `workspace` (`deck`, `display_map`, `lanes`, `pools`, `residency`, `state` + JSON), `swipe` (`scrub`, `suppress`), `switcher`, `shortcuts`, `onboarding_plan`, `journal` + `doctor`, `live` | ~12.5k / ~7.6k | All remaining pure-core unit tests (incl. 7 deferred from 1A) + differential JSON/state/doctor/layout probe vs Rust oracle + `pkg/verify` property tests |
| **2 (done)** | `spaceman.config` (`pkg/toml` strict v1 parse + comment-preserving edit) + `spaceman.store` (`std.sys.AtomicFile`, `Fs.lock`, `0600` state files, `parked-windows.json` salvage/quarantine, journal append/rotate, `agent.log`) + CLI `config`, `rules`, `workspaces`, `config-check`, `doctor` | ~5.8k / ~5.0k | Differential CLI parity vs Rust oracle on `config.example.toml`, edit/comment-preservation suite, corrupt-parked salvage, and `EPIPE` |
| **3 (done)** | `spaceman.runtime` (`caps: []`, platform-neutral!): `service Backend` + `Backend.Memory` (lifting `DisplayOutputs`, `ApplyOutcome`, `WindowAccessError`, etc. out of `macos`), `WorkspaceRuntime` (`cycle`, `switching`, `parking`, `modal_rescue`, `commands`, `drag`, `focus`, `memory`, `arrange`, `detach_tab`, `scratchpad`, `space_transition`, `per_display`, `input`), `InputSupervisor` state machine, and `spaceman.control` (mode-`0600` Unix socket + `ctl` CLI) | ~29k / ~68k | Cross-platform deterministic tests on Linux (porting the `src/app/tests` + `reported/` regressions), 3-tier DST (core chaos with injected persistence/AX faults, interaction bursts, idle drain), and paired `ctl` tests against Rust peer |
| **4 (done)** | `spaceman.macos` (sole FFI package, built on macOS): thin ARC ObjC/C boundary for AX observe/apply/observer thread, CGWindow/CGDisplay/CGEventTap, Carbon hotkeys (>32) + TIS, IOKit Secure Input, SkyLight (single-window focus + watchdog-guarded `Cmd+Tab`), `NSStatusItem`, `SMAppService`, app icons/catalog, `permission_guide.m`, plus headless/menu-bar-only daemon & live CLI probes | ~12k Rust + 1k ObjC / ~7.3k | Isolated dev bundle ID + `SPACEMAN_APPLICATION_SUPPORT`, live oracle `scripts/gauntlet.sh` pass on a disposable/test Mac (never an active desktop), restore-before-exit and crash-recovery parity |
| **5 (done)** | *(Shipped on native AppKit in `spaceman.macos` instead of `pkg/ui`; see `docs/blood-gaps.md`.)* Originally planned `apps/spaceman-agent` on `pkg/ui` + `ui.app` + `ui.desktop` + `ui.inbox.darwin`; all previously deferred features are now shipped: Settings (7 panes + modals + recorder + in-app update-channel switching), 4-step Setup Tour, Workspace HUD + interactive `swipe_scrub`, Drag Outline, Window Overlay, Ghost Slots, Focus Border and Dim Inactive Displays, Cmd+Tab Desk Switcher (`--symbolic-hotkey-watchdog`), offscreen 2x PNG previews, and updater integration (vendored Release v1 client in `vendor/release`) | ~31.9k / ~15.0k | Native AppKit UI complete across 32 `.m` files, 2,447 macOS tests passed (`--all-reaching`; 0 failed, 0 skipped, 0 refused), Linux parity `120/120` replay (100 byte-identical) and `200/200` CLI (197 byte-identical, 3 allowlisted non-exact), `blood lint` 0 findings, and release-protocol fixture suite |

## 6. Phase 1A Deferred Oracle Tests (7 total)

- `src/spacing/tests.rs` (4, need `Engine`/`LayoutTree` or `NavigationTile` wiring in 1B):
  `directional_focus_crosses_inner_gaps`,
  `resizing_a_gapped_window_moves_the_boundary_by_the_drag`,
  `keyboard_resize_and_balance_stay_inside_the_usable_rect`,
  `resize_to_sets_the_window_frame_through_gaps`.
- `src/scratchpad.rs` (2, need `Workspaces` residency in 1B):
  `toggles_cycle_through_windows_in_order`, `a_window_has_one_residency`.
- `src/reconcile/tests.rs` (1, needs `LayoutTree::weighted_flat` in 1B):
  `weighted_rows_preserve_cumulative_weight_rounding`.

## 7. Intentional Post-Oracle Alignments and Divergences

Frozen oracle remains `anomalyco/spaceman` `611e25195089729622d9d8c1c4d9174803f498a3` (`0.3.11`).
The following deliberate post-oracle alignments and bug fixes are kept intentionally:

- **Upstream `552f7703` (`#1029`):** log blocked-layout details (`cut_short`, `gone`, `unavailable`)
  and retire an unreachable parked tile's slot on a complete refresh without it while keeping its
  recovery frame saved and retried in `parked` and `inaccessible_since` (no custom `held_windows`).
- **Upstream `ae54efb7` (`#1032`):** allow a switch when at least one incoming tile was laid out, and
  exclude `layout.gone` windows from `live_incoming`.
- **Upstream `22e1f4d5` (`#1034`):** while automatic tiling runs, check trackpad swipe tap health
  (`CFMachPortIsValid`, `CFRunLoopSourceIsValid`, `CGEventTapIsEnabled`) every 5 s, reinstall an
  unhealthy tap (resetting `SwipeGate` and tearing down the old tap first), and retry failed
  installs while logging only the first failure in a row (clearing the latch on success or drop).
- **Upstream `56b237b8` (`#1037`):** plan an outgoing showing float whose app returns `.Unavailable`
  from the batch's WindowServer snapshot in `plan_park`, and in `park_outgoing` let a float whose
  `send_park` returns `.Unavailable` keep its durable recovery frame and workspace (marked
  `park_issued` for later `park_inactive` re-parking) instead of rolling back the switch; slow tiles
  still roll back, and `undo_park` keeps the refuted-`.Gone` guard.
- **Upstream `0b2df7cf` (`#1042`, fixing `#1041`):** during the startup recall window
  (`memory_in_startup`, reusing the existing lock-deferred and lock-paused startup check), when a
  scoped observation includes a non-floating window recalled to that workspace,
  `accept_scoped_observation` calls `Engine.set_keep_on_screen(.Keep)` for the next accepted
  observation (default `.Ignore`, consumed on accept so `spaceman replay` and frozen-oracle parity
  stay unchanged). When the workspace has at most one saved tile and two or more observed bound
  windows fill the canvas with straight splits within 16 px edge tolerance (`layout_from_cells`,
  via `Spacing.untile`), `Engine.accept` keeps the recalled tree if it already shows those cells
  (`layout_shows_cells`) and otherwise adopts the on-screen tree, syncing any missing,
  not-yet-retired saved slot beside it and clearing `fit`.
- **Upstream `0cccaf58` (`#1049`, runtime/recovery/settings subset):** ports unreachable
  parked-window exponential restore backoff (`1s..=32s` via `INACCESSIBLE_RESTORE_RETRY_MAX_SECS`,
  resetting on Space change/gesture or paused Space/frontmost change), `GoneCheck`
  (`Confirmed`/`Listed`/`Unreadable`, keeping Blood's `session_unavailable` guard on empty/absent
  snapshots), repeated `restore` log and `RestoreAll` journal deduplication, and
  `WorkerResult.Restored { failed, inaccessible }` so awake-and-unlocked `.Listed` cross-Space
  windows stay saved in `parked-windows.json` without blocking quit, restart, termination, or
  update (`#968`); compares `(id, frame)` pairs in `runtime_note_outputs`, compares full
  `DisplayOutput` equality in `DisplayOutputs.selector_for`, and adds index-based
  `DisplayOutputs.selector_at` (`#1019`); keeps raw `left_window` (including own-process Settings)
  in `focus_workspace_entry`'s `request_focus`, preserves prior `departed` and
  `modal_rescue_pending` when an own-process report keeps the same guarded `(window, app)`, and
  guards `move_focused_follow`'s failed-switch focus handoff with
  `!is_workspace_visible(runtime, target, outputs)`; surfaces `UPDATE_FAILED_PREFIX` install errors
  on `Ready` updates in Settings (warning ink, optional `update_detail` on
  `SM_SETTINGS_UPDATE_READY`); and adds elapsed time for still-open `secure_input_held` spans to
  `Doctor.Summary.secure_input_held.total_ms`.
- **Upstream `0cccaf58` (`#1049`, macOS native and modal-rescue half):** observes
  `NSWorkspaceWillPowerOffNotification` via urgent sticky bit `SM_STICKY_POWER_OFF` (never dropped
  on ring overflow) and drains `LoopHost.take_power_off()` in both `AppLoop.drain_fast_actions` and
  `AppLoop.tick` to pause and restore parked windows without setting `exit_intent` or
  `manually_paused` (so a cancelled shutdown stays alive and is not saved as a manual pause,
  `#963`); updates `spaceman_mac_screen_locked` to consult `CGSessionCopyCurrentDictionary()`
  (`kCGSSessionOnConsoleKey == false` or `CGSSessionScreenIsLocked`, accepting `CFBoolean` and
  `CFNumber`) so an unlocked `Apple -> Shut Down` / restart / logout prompt with `loginwindow`
  frontmost reports unlocked while keeping Blood's protection when the session dictionary reports
  locked/off-console before `loginwindow` becomes frontmost, and failing closed to
  `loginwindow_frontmost` when `CGSessionCopyCurrentDictionary()` returns `NULL` (`#963`); adds
  `is_offscreen_modal_bounds` (requiring `>= MIN_TILE_EXTENT` on both axes, center off every
  screen, and no `> 16 px` overlap on both axes) plus bounded (256-entry) title-free
  `modal_rescue_log_reject` on `WorkspaceRuntime`, and relaxes `sm_is_rescuable_window_element` for
  the app's `AXFocusedWindow` (`sm_is_rescuable_focused_offscreen_window`, layers `0 | 3 | 8`,
  allowing missing/empty/`AXUnknown` and known `WindowSubrole`s while rejecting
  tooltips/help tags/popovers/desktop) with bounded title-free `modal-reject` logs (`#963`); ports
  `sm_should_skip_missing_window_id` and `sm_check_missing_window_id` (using `status=` rather than
  `error=` to keep `agent.log` clear of recovery-gauntlet trigger words) plus `AXWindows`/`cg_layer0`
  counts on the unmatched layer-0 diagnostic (`#998`); logs once per `(AppInstanceId, layer)`
  (sorted, bounded by `SmObserveDiagLog`'s 256-entry cap) when a `Regular`, non-hidden, non-own,
  non-`loginwindow` app has no on-screen layer-0 window yet owns a visible-alpha `>= 50x50` window
  on a non-zero layer (`#897`); switches `drag_overlay.m`, `ghost_overlay.m`, `focus_overlay.m`,
  `switcher.m`, and `window_overlay.m` from the 250 ms disconnect poll timer to event-driven
  `sm_overlay_screen_watch_update` (`NSApplicationDidChangeScreenParametersNotification`, keeping
  `sm_overlay_disconnect_watch_update` solely for `hud.m`, `#1007`); times `AXFrontmost` with
  `sm_unanswered` (350 ms) in `focus.m` so `sm_focus_sequence_with` returns `SM_APP_UNANSWERED` when
  neither `AXFrontmost` nor AppKit activation succeeds; and deduplicates identical shared ObjC
  helpers across `wire.h`, `internal.h`, `runtime.m`, `ax.m`, and `overlay_panel.{h,m}` (keeping
  `permission_guide.m`'s `sm_guide_is_dark` separate because it defaults to light on `nil`).
- **Upstream `57be2d0c` (`#1057`, fixing `#1056`):** `park_table_note_escalation` moves a parked
  window's consecutive undone re-park count one past `REPARK_ATTEMPT_LIMIT` so `re-park escalation`
  is logged once per run of undone re-parks (reset when the window stays parked or displays change),
  even after the 2 s settle grace expires on an unmatched window or a failed unpark commit.
- **Keep manual pause across Install & restart (`#1062`):** when automatic tiling was manually
  paused (menu bar, Settings, `ctl pause`, or setup-tour Undo outside a setup hold), a successful
  `Install & restart` (`Installed` or `NeedsReopen`) atomically writes a one-shot, mode-`0600`
  `paused-after-update` marker in Application Support containing `<version>\n` (1..=128 bytes
  trimmed, shared with Rust `dev`). The next launch consumes and deletes it after acquiring
  `control.lock` and finishing fallible startup, staying paused before the first tiling pass only
  when the version matches `build_version` (so stale markers left by a downgrade to `0.3.11` are
  discarded). Resuming clears the pause and any pending marker directly without opening the Arrange
  preview; non-manual pauses, normal quits (including install-on-quit), logout, crash, reboot, and
  `ctl restart` stay unchanged.
- **Upstream `6cdab570` (`#1066`, fixing `#1065`):** in `guard_set_aside_sibling_focus`, when a
  non-empty `server_snapshot` still lists the previously focused window and
  `Backend.confirms_set_aside` is `false` (checked first so minimized/hidden windows keep their
  unhide grace), `focus_requests_is_closing_on_screen` treats the window as closed when
  `Backend.onscreen_window_frames()` still contains it and `Backend.frame` returns `.Err(.Gone)`
  (never `.Ok` or `.Err(.Unavailable)`), preserving `#970` handling for unobserved transient
  windows. Two Blood-only tightenings over `#1066`: it stays gated on a non-empty `server_snapshot`
  (preserving the "no snapshot proves nothing closed" invariant), and when
  `onscreen_window_frames()` omits the window it re-reads `Backend.window_server_frames()` so a
  closing animation that left WindowServer between the two reads is still guarded. Shared limit with
  Rust: a window ordered out while still kept alive in WindowServer looks like a window on another
  macOS desktop and is not held back.
- **Upstream `ae4c67b0` (`#1073`, fixing `#1072`):** in `swipes.m`, `sm_swipe_collect_touches` skips
  any `NSTouch` whose `type != NSTouchTypeIndirect` before reading `phase`, `normalizedPosition`, or
  `identity`, and ignores gesture events containing only unsupported touches (preserving genuinely
  empty frames) so direct touches never raise `NSInternalInconsistencyException` or look like a
  trackpad lift. Additional Blood tightenings over `#1073`: `sm_swipe_event_touches` skips
  `NSEventTypeDirectTouch` and catches unexpected `NSException`s from `allTouches`, and
  `sm_swipe_read_normalized_position` catches `NSException`s from `normalizedPosition` (because
  AppKit's getter checks an internal coordinate-space flag separately from `touch.type`, so an
  `NSTouchTypeIndirect` touch can still throw) and skips non-finite coordinates before incrementing
  `began` or `count`, logging once per process when an exception is caught.
- **Upstream `8e1cf18a` (`#1100`, fixing `#1097`):** `spaceman_mac_note_space_gesture` sets its own
  non-urgent sticky bit `SM_STICKY_SPACE_GESTURE` (`1u << 12`, keeping bit 7 reserved) instead of
  `SM_STICKY_ACTIVE_SPACE_CHANGED`, and `LoopHost.take_space_signal() -> Option<SpaceSignal>`
  replaces `take_active_space_changed()` with `SpaceSignal.Changed` outranking `SpaceSignal.Gesture`
  (`SpaceSignal.merged`). Both signals still cancel interruptible worker commands, clear the drag
  outline and ghost displays, schedule the settle recheck, and reset the paused inaccessible-restore
  backoff; only `.Changed` calls `agent_clear_focus_cues` (Mission Control still clears cues on its
  own path), so held three- or four-finger swipes no longer blink the focus border or inactive
  display dimming.
- **Upstream `c5340e52` (`#1101`, fixing `#1098`):** adds `desktop_application` and `focus_desktop`
  across `Backend`, `Platform`, and `focus.m` (`spaceman_mac_desktop_app`,
  `spaceman_mac_focus_desktop`), plus `FallbackEmptyPolicy` on `focus_requests_focus_fallback`. When
  closing the last visible window on a workspace (same-app close, cross-app quit, or delayed
  window report after a `focused = .None` exit cycle) leaves no fallback window and focus landed on
  a parked window, Spaceman hands the keyboard to Finder's desktop (`AXFrontmost = true` and
  `activateWithOptions:0`, with no window opened or raised) so typing does not reach the hidden
  window. Blood tightenings over `#1101`: reuses Blood's existing non-empty-snapshot cross-app quit
  and `DepartureGuard` exit guards (omitting `#1101`'s `note_closed_focus` / `input_since_or` check,
  so Blood still guards when `recent_input` is `.None` and holds a lingering exited app's delayed
  handoff even if input arrived before the parked window was reported); prefers an eligible
  foreign-homed pinned float visibly standing on the emptied workspace before focusing Finder;
  records `focus_tracker_note_focus_at` on handoff so a prior close-button click is not attributed
  to another display; skips early when `desktop_application()` is `.None` or `finder_pid ==
  holder.pid`; also skips
  when Finder owns a hidden Scratchpad window (in addition to parked, tiled, floating, and pinned
  windows); fails closed on `AXWindows` errors and checks
  `CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements)` (never
  reading `kCGWindowName`) to block when Finder owns a visible-alpha layer-0 window at least
  `100x100` pt on any Space (failing closed on non-finite/negative alpha or bounds, while ignoring
  idle Finder helper surfaces such as `64x64` and menu-bar strips); and re-checks both
  `spaceman_mac_focused_window == holder` (including `launched_at`) and
  that Finder is still neither hidden nor terminated before activating. Remaining limits: skipped
  when Finder is hidden, terminated, or has a window open; switching to an empty workspace,
  `move-window`, and `Cmd+M`/`Cmd+H` remain unchanged.
- **Upstream `88008132` (`#1107`, fixing `#1105`):** adds the 9th active Lab, `[labs]
  fullscreen_ignores_caps` (off by default; `LabFeature.FullscreenIgnoresCaps`, shown as
  `Fullscreen ignores size caps` under Settings > Labs > Window tools with deep-link slug
  `fullscreen-ignores-caps`, editable via `spaceman config get|set|reset
  labs.fullscreen_ignores_caps`, and documented in `config.example.toml`). When enabled,
  `fullscreen_frame` returns `settings.usable()` (keeping outer/per-edge and per-display padding)
  instead of `settings.single()` across all seven Fullscreen Layout frame sites: `project_deck`,
  `navigation_tiles_for`, `focus_window_frame`, `apply_gesture_preview`, abandoned-gesture restore
  while the mouse button is held, cross-display `.Monocle` drag outlines, and `.Monocle` Ghost
  Slots with zero bound tiles; leaving Fullscreen Layout or turning the Lab off caps lone windows
  and stacks again,
  and `WorkspaceRuntime.replace_config` calls `mark_all_exact_spacing` when the switch changes.
  Blood tightening over `#1107`: toggling `fullscreen_ignores_caps` in Settings > Labs queues
  `UiAction.Retile` (matching `SetSpacing`, ignored while paused) so the active layout updates
  immediately instead of waiting for the next fallback refresh. Root CLI help is unchanged; against
  the frozen `0.3.11` oracle, `apps/spaceman-dev/cli/compare.blood` allowlists the 5 directly
  affected `parity-cli` cases (`root_help_config`, `config_help_long`, `config_no_sub`,
  `config_unknown_sub`, and `config_get_retired_lab`, bringing `CLI_ALLOWED_NON_EXACT` from 3 to 8)
  via strict single-occurrence `CliByteDelta` checks so every other byte remains exact. Opted-in
  users downgrading to Rust `0.3.11` must remove `fullscreen_ignores_caps` from `[labs]` (or turn
  the switch off in Settings > Labs before downgrading).
- **Second-and-later tiled window recall under a first-window route rule:** when an app has a default
  first-window `route` rule, the first tiled window follows the rule and subsequent tiled windows
  already matched by recall return to their remembered enabled, in-scope workspace (`.Inferred`).
- **Transient `.Unavailable` frame-write backoff:** `ApplyOutcome.Unavailable` backs off
  exponentially (`250ms..8000ms`) instead of counting toward `constrained`, so slow-starting apps
  are never permanently frozen.
- **Left/right Option key split (`#476`):** `[shortcuts] option_key = "both" | "left" | "right"`
  (plus a Settings > Shortcuts picker). Default `"both"` is omitted from `config.toml` and keeps
  every shortcut on Carbon; `"left"` or `"right"` moves plain `Option` and `Option+Shift` chords to
  an active `CGEventTap` (skipping the Option-layer punctuation exclusion so the other Option key
  types normally) while `ctrl+alt` and `cmd+alt` chords stay on Carbon for Secure Event Input and
  conflict reporting. Opted-in users downgrading to Rust `0.3.11` must remove the `option_key` line
  from `[shortcuts]` (or click Reset to defaults before downgrading).
- **Per-display gap overrides and 64 pt edge sliders (`#1058`):** adds config-only
  `[settings.displays.<selector>.gaps]` overrides (reusing `DisplaySelector`: `main`, `secondary`
  for the first non-main display, exact display name, or UUID from `spaceman displays`), layered
  global -> role -> name -> UUID with explicit `0` overriding inherited and `outer` values, and
  raises Settings > Layout screen-edge sliders (`Screen edges`, `Top`, `Bottom`, `Left`, `Right`)
  from `32` to `64` pt (`Between windows` stays `32` pt; `config.toml` still accepts up to `48`
  inner and `128` edge). Opted-in users downgrading to Rust `0.3.11` must remove any
  `[settings.displays...]` tables from `config.toml`.
- **Own-process focus neutrality, resumed-restart guard, and activation-hold filtering:** Spaceman's
  own PID (such as Settings) leaves `DepartureGuard`, `ResumedFocusGuard`, `shown_focus`, and
  empty-desktop click tracking untouched, so closing Settings on an empty workspace does not snap
  back to a parked workspace. `probe_activation_space_transition` also skips `is_own_process`, and
  `record_settled_window_server` preserves `settled_frontmost` and `settled_focused` while
  Spaceman's own process is frontmost (or `frontmost` is `.None` and `focused` is own-process), so
  reopening and closing Settings does not arm a bogus 700 ms hold; the Settings window sets
  `NSWindowCollectionBehaviorMoveToActiveSpace` so activating it from another macOS Space moves it
  to the current Space instead of sliding. Unfocused activation holds are likewise skipped when
  `frontmost_focus_is_desktop()` is true (also clearing an active `activation_hold` early) or when
  an app's only off-screen WindowServer surfaces are smaller than 100x100 pt on either axis.
- **Tiled cross-display recovery frame:** `incoming_recovery_target` relocates recovery frames
  across still-connected displays for tiled windows (keeping floats on their actual dragged display).
- **Unreadable WindowServer guard:** for a live process with an absent or empty supplied snapshot,
  `confirm_gone_with` does not confirm absence while displays are asleep, the screen is locked, or
  `window_server_frames()` returns `.None` (exited processes still confirm gone, and a non-empty
  supplied snapshot remains authoritative).
- **Per-line UTF-8 skipping in `read_journal`:** `spaceman.store.read_journal` decodes each line as
  UTF-8 and increments `skipped` on malformed bytes (matching `read_journal_from` and the oracle's
  own doc comment on skipping crash-truncated lines), rather than aborting the entire `doctor` or
  Activity read via `BufReader::lines()`.
- **Open-anomaly `total_ms` in `spaceman doctor`:** `Doctor.Summary.new` adds each still-open
  anomaly's saturating elapsed duration (`now_ms - began`) to `total_ms` (saturating) as well as
  `longest_ms`, so `doctor` never reports `total` shorter than `longest` for open anomalies.
- **Bounded `window-memory.json` writes:** `spaceman.store.encode_window_memory` (used by both
  `save_window_memory_at` and `Backend.Live.persist_window_memory`) leaves payloads at or under
  4 MiB byte-identical and deterministically evicts the oldest apps (by `updated_at`, then
  `bundle_id`) and their `returning` entries when larger, so the next startup never discards the
  whole file.
- **Setup Tour `open_setup` and `open_arrange` reuse:** with the four-step Setup Tour shipped
  (`apps/spaceman-agent/onboarding.blood`, `mac/onboarding.m`, `mac/onboarding_stage.m`),
  `LoopHost.Live.open_setup` and `LoopHost.Live.open_arrange` open the native tour directly
  (`OnboardingTour.manual` and `OnboardingTour.resume_arrange`), reusing and bringing forward an
  already-active first-run or resumed-arrange tour so its startup hold stays intact instead of being
  replaced by a manual tour.
- **Per-app Accessibility-blocked switch-through and failed-switch toast:** when macOS returns
  `kAXErrorAPIDisabled` for a single running app while `AXIsProcessTrusted()` remains `true` (for
  example, an app whose bundle was replaced on disk while running), `apply.m` and `observe.m` track
  that app incarnation in a mutex-guarded, fixed-capacity set (cleared on any
  non-`kAXErrorAPIDisabled` result, app eviction, or incarnation mismatch; gated on global trust).
  `restore_incoming`, the incoming layout gate in `switching.blood`, `park_outgoing`, and
  `SwitchBatch.write_permits` skip such windows instead of rolling back the switch, preserving
  existing `parked-windows.json` recovery records, never writing a fake record for an unparked
  window that stayed at its original frame, excluding blocked windows from entry and repeat focus,
  and throttling `restore_visible` retries without arming `close_recheck` or modal rescue. Slow or
  hung tiles without per-app `kAXErrorAPIDisabled`, global trust loss, and lone refuted-`Gone`
  tiles still roll back as before. Separately, when an explicit workspace switch (`SwitchWorkspace`,
  `SwitchTarget`, `SelectWorkspace`, `WorkspaceBackAndForth`, `StepWorkspace`, `Swipe`) fails with
  a non-cancelled error while awake and unlocked, `AppLoop` publishes a brief, title-free HUD toast
  (skipping `"No previous workspace"` and sanitizing non-`Workspace `, raw-target, or path-bearing
  messages to `"Could not switch workspace"`).
- **Hung-app AX short-circuiting and observer recovery:** `apply.m` and `focus.m` short-circuit
  additional AX calls on the same hung app (including `AXEnhancedUserInterface` reads/writes,
  still queueing the restore on `kAXErrorSuccess` or `kAXErrorCannotComplete` so an in-flight
  disable cannot leave assistive UI off, and remaining sibling windows in `sm_apply_group`,
  keeping a dragged sibling `Deferred`) once a call hits `SM_AX_UNANSWERED_MS` (350 ms).
  `sm_with_managed_window_attempt` sets `*out_unanswered` only on timed-out AX calls (never instant
  lookup errors, `kAXErrorAPIDisabled`, or sub-350 ms transient errors) while still retaining cached
  handles on unanswered lookups, and `events.m` resets `AXObserver` retry backoff when Accessibility
  transitions to trusted.
- **Off-Space cached AX handles:** `sm_managed_prune_app` retains cached `AXUIElementRef` handles
  while WindowServer still lists their `CGWindowID` (and `observe.m` caches native-fullscreen
  handles), treating a transient empty non-NULL WindowServer list (or one with zero valid
  `kCGWindowNumber` entries) as unknown so cached handles stay retained, and evicting on
  `kAXErrorInvalidUIElement` or confirmed WindowServer absence so native-fullscreen tile memory
  survives the omission settle window.
- **Cross-app quit focus handoff guard:** `guard_set_aside_sibling_focus` keeps same-app `#746`/`#876`
  behavior unchanged and also holds back a cross-app handoff to a hidden workspace when the
  previously focused listed window's app has exited (`!is_process_running`), a non-empty
  WindowServer snapshot omits that window and every owned window of the exited app (`#735`), and
  `frontmost` is present (never guarding unlisted transient windows per `#970`). On a
  `focused = .None` cycle, `departed` is attached to the `DepartureGuard` scoped to `guard.app` so
  a delayed window report from the same handed-off app stays held. Once the exit cycle has replaced
  the guard with the handed-off app (or cleared it), activating a different app or relaunching
  follows immediately; if the exited app's replacement PID becomes frontmost on a hidden workspace
  in the very same cycle before the exit is consumed, it is held as the exit handoff (matching the
  existing cross-app exit branch). The same exit check (`focus_requests_app_confirmed_exited`)
  also guards chained handoffs when the currently held `DepartureGuard` app exits while parked or
  after an earlier cross-app quit (for example, `move-app` without follow leaving a workspace empty,
  or a second guarded app quitting in sequence), replacing the guard with the newly handed-off app,
  carrying `guard.departed` across a `focused = .None` cycle when a guarded window was present, and
  focusing a remaining visible candidate on the target workspace's display when one exists.
- **Accessibility-free bundle ID seeding (`Backend.app_bundle_id`):** before departure sweeps and
  journal checks, `seed_missing_app_bundles` probes each unseeded tracked app (known, parked, or
  owned) and `Unavailable` app at most once per live incarnation via `Backend.app_bundle_id`,
  backfilling `runtime.memory.bundles` and empty restored `known_apps` placeholders (non-owned
  `Unavailable` apps are kept only when already present in `window-memory.json`, so double-restarts
  while locked stay tracked without polluting `bundles`). Seeded instances stay in
  `seeded_bundles` until a non-empty `Complete` observation arrives, and `record_window_memory`
  skips both locked/asleep spans (including stale all-`Unavailable` unlock snapshots) and bundles
  with an owned seeded-only instance so saved multi-window titles and documents are never
  overwritten with `.None`. In addition, `carry_unobserved_identities` keeps saved
  `document`/`title` on multi-window entries not yet present in `identities` (such as windows
  still parked off-screen after a `--keep-parked` restart) when an unused saved placement matches
  `(workspace, frame, floating)`. Bundle seeding shares `memory_seed_app_bundle` across
  `pins.blood`, `switching/launch.blood`, and `probe_app_bundle`, and probed window titles are
  tagged `CachedIdentityOrigin.ProbedTitle` so a rule-probe title does not clobber or masquerade as
  a full observed identity (preserving saved `document` and observed metadata).
- **Locked-screen startup recall and relaunch recall:** when `restore_window_memory` runs (or the
  startup recall window is still open with no bundles seen) while `screen_locked()` or
  `displays_asleep()` is true, `startup_deferred_by_lock` holds the 60 s startup window until the
  first unlocked observation that is not entirely `Unavailable`. Departures record `DepartedApp`
  (monotonic `at`, `earliest_unix_ms`, `unix_ms`, and `DepartureLockState`, capped at 256 entries
  evicting oldest by `at`); live departures pause across lock, expire 30 s after unlock, and match a
  new instance across lock only when `launched_at` falls within
  `[earliest_unix_ms - 5s, unix_ms + 30s]` (with `earliest_unix_ms` bounded up to 60 s back to the
  prior departure sweep, falling back to monotonic elapsed time when either timestamp is 0), so
  prompt restarts while locked recall on
  unlock while later cold launches do not. `lock_started_at` pauses open recalls (and any
  still-open startup recall window) across lock and stale all-`Unavailable` unlock snapshots,
  shifting their start instants forward on unlock so remaining time is preserved. Because idle
  fallback retiles are skipped while locked or asleep, `events.m` also observes
  `NSWorkspaceScreensDidSleepNotification` and immediate distributed `com.apple.screenIsLocked` /
  `com.apple.screenIsUnlocked` notifications (`SM_STICKY_SESSION_LOCKED`), `spaceman_mac_screen_locked`
  also checks `CGSessionCopyCurrentDictionary()`'s `CGSSessionScreenIsLocked`, and `AppLoop` sends
  a zero-AX `WorkerCommand.NoteSessionLocked { at }` once per lock/sleep edge (including a fallback
  from `agent_refresh_due_awake`) ordered before any unlock `Retile` or queued input.
- **In-place inline-table shortcut edits:** `Edit.SetShortcut` preserves non-empty inline `bindings = { ... }` and root `shortcuts = { ... }` tables in place via `pkg/toml` (keeping valid TOML and detached-comment section order) instead of promoting them to `[shortcuts.bindings]` / `[shortcuts]` as oracle `agent/src/rules/shortcuts.rs::promote_table_at` does for `toml_edit` (see `docs/blood-gaps.md` section 3 and `edit_parity_tests.blood`).
- **Straddling pinned-float overlay deduplication:** pinned floating windows that straddle multiple
  monitors are deduplicated across managed visible displays using full screen bounds so the window
  overlay shows them once on their owning display.
- **Status-item layout tile stroke clip:** `status_item.m` clips layout tile strokes inside an inset
  rounded rect so tile outlines stay crisp without bleeding outside the glyph bounds.
- **Window overlay typography, corners, and hint fade:** `window_overlay.m` keeps AppKit's named
  `NSFontWeight*` constants, circular rounded rects (`CGPathAddRoundedRect` and `overlay_draw.m`'s
  `CGPathCreateWithRoundedRect` helper), and a single-slot hint opacity fade (restarting from 0 on
  control change instead of overlapping two hint lines in a cross-fade) to avoid unnecessary
  CoreGraphics rendering churn.
- **Per-display recall pool check:** `can_recall_to` resolves `workspace_for_known_frame` under
  `per_display_workspaces` and single-display `ManagementScope`, keeping recalled windows within the
  eligible workspace pool for their display (`ManagementScope.manages_selector` itself stays
  identical to oracle `src/app.rs`, matching only literal `.Secondary` rather than `.Preferred(id)`
  after `sync_display_pools`).
- **Sleep and screen-lock main-loop pacing:** `AppLoop.can_pace_for_sleep` ignores
  `focus_follows_mouse`, and screen-lock pacing is gated on `is_session_lock_noted()` with a 1 s
  post-wake grace period so awake ticks incur zero extra lock-check IPC.
- **HUD inner tile and icon snapping:** HUD inner tile frames and app icons snap to the latest
  layout, presence, and behind-dim state while workspace cells spring, avoiding extra per-tile and
  per-icon CoreGraphics spring state.
- **Bounded `agent.log` rotation on reopen failure:** `agent.log` rotation preserves
  `agent.log.prev` across a transient reopen failure and truncates in place only once the open fd
  exceeds `2 * SM_LOG_LIMIT` (10 MiB), rather than truncating immediately on any reopen failure.
- **Ambiguous quit handoff and exited-app focus guard:** cross-app quit handoff handles ambiguous
  multi-workspace targets safely, and `note_listed_focus` ignores focus reports for an exited app.
- **`inaccessible_since` sleep/lock and probe handling:** `inaccessible_since` is skipped while
  asleep, locked, or unreadable, and cleared on unrefuted `.Unavailable` when `Backend.frame`
  succeeds.
- **Confirmed-gone park retirement:** `plan_park`, `write_park`, and rollback confirm `.Gone` before
  retiring a window via `retire_confirmed_gone_window`; for an unparked window still listed in
  `OptionAll` while awake and unlocked, a readable on-screen snapshot omitting it skips parking when
  set aside or already marked off-desktop (floats) and retires ordered-out closed windows as
  `.Gone` instead of blocking workspace switches for `INACCESSIBLE_GRACE_SECS`.
- **`restore_visible` Space-change bypass:** `restore_visible` bypasses its throttle across a Space
  change and schedules `close_recheck` to settle promptly.
- **Dual-display pinned-float workspace resolution:** cycle, layout, and fullscreen resolve a
  pinned floating window's workspace for its owning display on dual-display setups.
- **`DeliveryWatch` lifetime:** `DeliveryWatch` enforces a 3 s max age and clears on lock, sleep,
  wake, and Secure Input.
- **`settled_onscreen_probe` filter:** `settled_onscreen_probe` applies a 100 pt filter before
  treating a probed frame as settled on screen.
- **Inconclusive empty WindowServer snapshots:** `DepartedSpaces.prune` and the same-app sibling
  guard treat an empty WindowServer snapshot as inconclusive rather than proof of absence.
- **`window_is_alive` while asleep or locked:** `window_is_alive` returns `true` when asleep or
  locked and WindowServer is unreadable.
- **Restored float ordering and handoff:** `settle_restored_float` runs before `app_holds_route`,
  and `Workspaces.hand_float_to` preserves `last_focused_float`.
- **Zero-disk `.NoteSessionLocked`:** `worker.blood` skips `config.toml` stat/reload on
  `.NoteSessionLocked` so lock-edge recording never touches disk (any pending edit reloads on the
  next command).
- **Bare control socket path rejection:** `Server.listen_at` rejects bare socket filenames (empty
  parent, e.g. `SPACEMAN_APPLICATION_SUPPORT=""`) with `"control socket path has no parent"` before
  any filesystem call, rather than calling `create_dir_all("")` and failing in
  `set_permissions("")`.
- **Validated `Workspaces.restore_focus_intent`:** `restore_focus_intent` delegates `tile` to
  `restore_last_focused_tile` (`has_slot`) and keeps `float` only while owned by `workspace` or
  pinned, preventing a failed switch or rollback that retired a `.Gone` slot from restoring a
  dangling `last_focused` entry that fails `WorkspaceState.validate()` (oracle `src/workspace.rs`
  copies both fields unchecked).
- **Restore retry throttle ignores park writes:** `restore_retry_deadline` reads
  `park_table_last_restore_write` (`.Restoring` phase only) rather than `park_table_last_write`
  (which also included `.Settling` park timestamps), so a freshly parked window whose workspace
  becomes visible within 1 s (display reconnect, config reload, or pin rule) restores immediately
  instead of waiting out the restore retry interval.
- **Confirmed-gone cleanup for absent parked tiles:** `reconcile_display` calls
  `retire_gone_absent_parked_tiles` before slot reconciliation for absent parked tiles whose app
  would be treated as complete, empty, or terminated (for example, closed while a `.Restoring`
  retry was throttled), durably dropping their `ParkRecord` once process exit or absence from both
  WindowServer and Accessibility confirms closure, holding the app as unavailable when closure
  cannot be verified or `persist_parked` fails, and leaving windows still listed by WindowServer
  untouched.
- **Durable unpark before dropping scratchpad or reveal-gone ownership:** `mark_scratchpad`,
  `park_scratchpad_window`, `summon_scratchpad`, and `sync_scratchpad` commit `ParkRecord` removal
  before releasing workspace or scratchpad ownership on `.Gone` (keeping ownership if
  `persist_parked` fails), and `sync_scratchpad` keeps hidden entries while asleep, locked, or when
  `confirm_gone` cannot confirm absence from WindowServer. `switch_with` and `move_workspace`
  likewise keep ownership on `.Gone` when `commit_unpark` rolled back a failed persist.
- **Unlock-zoom re-park guard and unscaled sizing:** `is_expose_thumbnail` also skips slight
  WindowServer scale-downs (1+ px smaller on either axis, neither axis larger) while Accessibility
  remains parked off-screen (`!ax.shows_on(displays)`), `server` stays within
  `RESTORE_CONFIRM_TOLERANCE` of `ax`, and no display contains `server`'s center, avoiding the
  macOS unlock-zoom double re-park (which otherwise pulls parked windows a few pixels onto screen
  and burns 2 of 3 `REPARK_ATTEMPT_LIMIT` attempts; also present in the oracle). Genuine re-parks
  size `parked_frame_clear_of` with `max(server, ax)` width and height when `Backend.frame`
  succeeds.
- **Per-PID on-screen snapshot lookup:** `spaceman_mac_observe_snapshot` queries
  `[NSRunningApplication runningApplicationWithProcessIdentifier:]` for the sorted distinct
  non-self PIDs owning on-screen normal/floating windows instead of scanning
  `NSWorkspace.sharedWorkspace.runningApplications` plus an `extra_pids` fallback. This avoids
  synchronous LaunchServices `_fetchDynamicProperties` XPC calls for every background process on
  each worker snapshot and yields deterministic ascending-PID application order.
- **Coarse-only pump coalescing timer:** `spaceman_mac_pump` arms its `CFRunLoopTimer` + synthetic
  `NSEvent` wake only when `tolerance_ms >= 50` (such as 250 ms / 100 ms sleep and lock pacing) and
  passes `untilDate` directly for 5-12 ms awake ticks, because `CFRunLoopStop` does not exit
  `nextEventMatchingMask:untilDate:` and posting a synthetic `NSEvent`/`CGEvent` at 40 Hz uses more
  CPU and interrupt wakeups than `untilDate`.
- **Post-apply and post-restore window-memory frames:** `record_window_memory` returns early when
  `Backend.window_server_frames()` returned `.None` even if `observation.applications` is empty
  (avoiding wiping `pending` or shrinking saved multi-window memory to only parked windows). When
  unlocked and `reconcile_display` applied placements, it refreshes `Backend.window_server_frames()`
  once so `pending` pairs post-apply frames with post-reconcile `RememberedTile`s, and resets
  `since` for unparked windows not in `parked_before` whose frame changed during the cycle (so a
  bouncing window re-applied to its pending frame does not commit early). Otherwise it overlays
  already-fetched `onscreen_frames` for windows in `parked_before` no longer in `runtime.parked`
  with zero extra IPC, preserving `since` and avoiding stale parked frames in `pending`. A failed
  (or unexpectedly empty) post-apply refresh or a missing post-restore `onscreen_frames` entry marks
  the affected bundle unavailable for that cycle, dropping it from `current`/`pending` without
  staging or committing a stale frame or shrinking settled memory.
- **Window-memory recording, flush, and recall fidelity:**
  - `seeded_bundles` holds `record_window_memory` only while saved memory for that bundle contains
    a `title` or `document`, so parked-only single-window or identity-less apps still record
    settled placements after a `--keep-parked` restart.
  - `record_window_memory` holds bundles with saved memory while any sibling window remains live in
    `released_set_aside_tiles` (hidden/minimized) or `fullscreen_tiles.by_window` (native
    fullscreen), preventing a partial overwrite that strips saved multi-window identities.
  - `WorkerCommand.Stop` flushes `memory.pending` entries that have already held for
    `MEMORY_SETTLE_SECS` (using `lock_started_at` as the cutoff when set, and skipping when locked
    without a recorded lock start) before logging `.Stop`; sub-10 s entries stay uncommitted and
    `status.close_recheck` is unchanged.
  - `prepare_recall` filters to windows on a managed display that are not ignored before clearing
    `seeded_bundles`, consuming `considered`/`seen_bundles`/`departed`, and passing `presented` to
    `open_recall`.
  - `prepare_recall` allows a non-former-tile `.Floating { cause: .Automatic }` window whose traits
    now tile (for example `resizable` flipping `false -> true` during launch) to claim a
    remembered tiled placement.
  - For a default first-window `route` rule, `prepare_recall` avoids pinning the first observed
    non-floating window when a sibling in the same batch claims a route-holding placement on the
    rule's canonical target workspace, recording `RecalledPlacement.reserved_route` (covering both
    tiled claims and recalled manual floats via shared `recall_float_blocked`) and exposing
    `memory_reserves_route` to `affinity.blood` so both same-batch reverse-order restarts and
    outstanding claims from earlier cycles (even when temporarily omitted) hold the route.
  - `restores_arrangement` resolves each saved placement's display pool (and filters with
    `memory_can_recall_to`) so multi-display arrangements sharing one canonical workspace number
    under `per_display_workspaces = true` still recall. `PerDisplayRollback.rehome_pool` also
    rehomes `recall.claimed` entries (clamping frames to the main display).
  - `note_departure` records `.Locked` when `lock_started_at.is_some()` as well as when
    `session_locked()`, and `probe_app_bundle` retries transient `.None` results with a 5 s backoff
    (up to 3 attempts) while keeping `.RememberedOnly` skips eligible for a later `.AnyValid` probe.
  - `normalized_exact_title` truncates through `normalize_title` (`MEMORY_MAX_TITLE_LEN` scalars)
    before lowercasing so overlong candidate titles match their truncated saved titles in Tier 2.
- **Dwindle recall reorientation and same-bundle sibling weights:** when `LayoutMode.Dwindle`
  recalls an outer tile beside a promoted `auto_axis` split whose children all match one
  single-sided remembered branch and whose restored sibling frame has a different longer axis,
  `layout_insert_remembered` wraps and reorients that subtree with `retain_reorient_dwindle`
  instead of flattening it into a 3+ child split (manual splits, flat N-ary remembered splits, and
  `Columns` mode stay flat). `recall_mark_matching_branches` and `recall_side_for_subtree` also
  stop double-counting multiple same-bundle remembered branches against a single leaf.
- **Transient `window_owners` misses in stale-park recovery:** `spaceman_mac_window_owners` returns
  `SM_ERR_UNAVAILABLE` when `CGWindowListCopyWindowInfo` returns `NULL` and reports normal-layer
  windows owned by a live, non-zombie, same-user non-self PID whose `NSRunningApplication` lookup
  returned `nil` in `WindowOwners.unresolved` (`Backend.window_owners` returns
  `Option<WindowOwners>`). `recover_stale_parked_windows` skips caching on `.None` and backs off
  `unresolved` windows (2-32 s, logged once) instead of permanently caching them in
  `unmovable_stale.ignored` (including when `proc_pidinfo` transiently fails while `kill(pid, 0)`
  succeeds); confirmed exclusions (non-normal layer, `Prohibited`, own app, zombie, dead/other-user
  PID) are still cached immediately. Activation-hold probing in `space_transition.blood` also skips
  inferring absence when `onscreen.unresolved` is non-empty.
- **Durable unpark before releasing remaining ownership paths:** `float_liveness` (exited parked
  floats and hidden-workspace exited tiles), `reconcile_display` (absent parked tiles via
  `retire_gone_absent_parked_tiles`), `route_before_reconcile` (failed initial float park),
  `float_tab` and `hidden_tab` (native-tab handoffs, holding the incoming tab out of adoption,
  retaining `pending_hidden_tab_handoffs` and the pending scratchpad summon destination via
  `commit_summon_unpark` so the transfer retries once persistence recovers), `RestoreAll`,
  `UndoArrangement`, and `sync_scratchpad` (when the Scratchpad Lab is turned off) keep workspace,
  float, or hidden scratchpad ownership whenever a window's `ParkRecord` remains in
  `runtime.parked` after a failed restore or failed `persist_parked`.
- **In-app auto-updater and channel switching:** stamped builds run the Release v1 updater in
  isolated `--internal-update-{check,stage}` subprocesses with in-app update-channel switching in
  Settings > General. `config.toml` and the CLI stay strictly `stable` | `dev` for backward
  compatibility (never adding or writing `beta` to `config.toml`); `beta`-stamped builds stay on
  `beta` unless a version-matched mode-`0600` `updates/beta-channel-override` marker
  (`<stable|dev>\t<beta_version>\n`, updated in Settings or via `spaceman config set` /
  `reset update_channel` on a `beta`-stamped `anomaly.spaceman` bundle editing the active
  Application Support `config.toml`, and cleared on cross-channel apply)
  matches an explicit `settings.update_channel`, so leftover Rust channel settings are ignored.
  Cross-channel switches require explicit confirmation, while `stable`- and `dev`-stamped builds
  follow `config.update_channel()` (default `stable`). Helper subprocesses forward
  `SPACEMAN_CONFIG` when overridden (still skipping auto-relaunch), and `AgentPaths.resolve`
  joins relative `SPACEMAN_APPLICATION_SUPPORT` and non-empty `SPACEMAN_CONFIG` onto cwd without
  lexical `..` folding (before the dev-isolation guard) so `Cmd+Tab` watchdog marker paths stay
  absolute and preserve POSIX symlink semantics without changing `spaceman-cli`
  `config path`. Staging enforces `LSMinimumSystemVersion` against the host macOS version
  before completing, and cleans up both `.spaceman-update-*` and legacy `.Spaceman-update-*` stale
  staging directories (failing closed on unreadable or corrupt `updates/retained-recovery`).
- **Read-only `spaceman ctl state` and `spaceman ctl subscribe` v1 (`#621`):** adds title-free,
  document-free JSON v1 live state snapshots (`version`, `mode`, `focused`, `focused_workspace`,
  `displays`, `workspaces` including hidden and empty enabled workspaces) as a one-shot `ctl state`
  command and
  a newline-delimited `ctl subscribe` stream (Blood-only, zero `config.toml` changes, zero extra
  Accessibility IPC when no subscribers are connected). `Server` promotes `subscribe` connections
  into a separate bounded pool (`MAX_SUBSCRIBERS = 16`, `SUBSCRIBER_WRITE_TIMEOUT_MS = 5_000` only
  while stalled mid-write, O(1) latest-snapshot coalescing behind in-flight lines) so active
  streams never consume `MAX_CONCURRENT_CLIENTS` (`4`). Extends `COMMAND_USAGE` and `ctl --help`
  beyond frozen `0.3.11`; `root_usage`, `root_help`, and non-macOS CLI behavior stay unchanged.
  When `per_display_workspaces` is enabled, `(display, id)` uniquely identifies a workspace.
  Streamed focus and layout updates run live while `mode` is `"automatic"`; while paused,
  subscribers keep the last snapshot with `mode: "paused"` (one-shot `ctl state` still reads fresh
  focus). `focused` stays `null` when no window is focused; the additive `focused_workspace` field
  (`{ "workspace", "display" }` or `null`) reports the focused visible managed workspace even when
  empty. For a freshly reported managed window that is neither pinned nor parking-exempt, it maps
  that window's workspace to its display's visible workspace via `visible_workspace_for_display`
  (so paused one-shot reads match `focused.display`, and `focused.workspace` when visible, while a
  restored hidden-workspace window reports the workspace still shown on its display); otherwise
  (empty workspaces, pinned/parking-exempt windows, and unmanaged windows) it shares in-memory
  `current_focused_visible_workspace` and `managed_visible_workspace_focus` with `#1076` at zero
  extra Accessibility or WindowServer IPC, returning `null` outside `runtime.scope`. Moving focus
  between two empty visible workspaces therefore emits a new snapshot. Window titles remain
  excluded.
- **Distributed workspace-change notification v1 (`#1076`):** posts
  `anomaly.spaceman.workspace-changed` on `NSDistributedNotificationCenter` (current user login
  session only, `deliverImmediately:YES`, `object:nil`) for the release bundle, and
  `anomaly.spaceman.blood-dev.workspace-changed` for `SpacemanDev.app` and unbundled binaries
  (Blood-only, zero `config.toml` or CLI changes, zero user-command execution, zero extra
  Accessibility IPC). Fires on completed automatic cycles when the first non-empty snapshot settles
  (`reason: "initial"`), a surviving managed display switches workspace (`"switch"`), the managed
  display ID set changes (`"displays"`), or the focused `(display, workspace)` pair moves across
  visible workspaces/displays (`"focus"`, sharing `current_focused_visible_workspace` with
  `workspace_menu`). `userInfo` carries only `version` (`1`), `reason`, optional `workspace` /
  `display` and `previous_workspace` / `previous_display` (omitted when absent, never `NSNull`), and
  `displays` (`[{ "id", "workspace" }]`, managed displays only, unlike `ctl state` which lists every
  display with a visible workspace), matching `ctl state` v1 IDs with zero window titles, document
  paths, window IDs, PIDs, display names, or bundle IDs. When multiple things change in one cycle,
  `reason` precedence is `"switch"`, then `"displays"`, then `"focus"`. Like `ctl state`'s
  `focused_workspace` (and unlike its window-based `focused` field), `workspace` / `display` can
  name a chosen empty workspace or the managed display under a focused pinned or unmanaged window.
  Listeners starting after Spaceman
  still call `spaceman ctl state` once for initial state.
- **Behind-window focus border, instant snap, and fixed-width menu bar labels (`#1007`, `#1008`,
  `#1004`):** `UiFocusBorder` and `SM_WIRE_FOCUS_CUES` carry the focused `window_id` (skipping
  `0` / `kCGNullWindowID`), and `focus_overlay.m` draws the 2 pt ring strictly outside the window
  (concentric 14 pt outer radius) on a non-floating `SmFocusBorderPanel` (unconstrained by
  `constrainFrameRect:toScreen:`) ordered directly behind the target window via
  `orderWindow:NSWindowBelow relativeTo:` at the target's `kCGWindowLayer` (queried via
  `CGWindowListCreateDescriptionFromArray` without reading `kCGWindowName`, hidden if missing or
  outside `0..<NSMainMenuWindowLevel`; inactive-display dim panels stay at `SM_LAYER_CLICK_THROUGH`).
  The 0.14 s focus-border slide spring is removed so focus changes, moves, and resizes snap
  immediately with zero display-link ticks while already visible, keeping only the 33 ms / 90 ms
  reveal and leave alpha fades (snapped on Reduce Motion). `status_item.m` renders workspace labels
  in 12 pt regular SF Mono (vertically centered in the 16 pt template image) and numbers-only mode
  in monospaced menu-bar-sized system font so labels stay fixed-width across letters and digits.
  No new `config.toml` keys are added.
- **Control-socket `move-window` and `switch-target --display` (`#927`):** `spaceman ctl
  move-window --window ID WORKSPACE [--display ID]` (options in any order) moves one managed window
  by `window_id` without switching any display, warping the pointer, or taking keyboard focus,
  except handing focus to a remaining visible window when parking a focused window off-screen (still
  without moving the pointer; no `--follow` in v1; refuses unknown flags before connecting), and
  `spaceman ctl switch-target
  WORKSPACE --display ID` shows that display's workspace including empty ones (refusing `--display`
  combined with `--slot` or `--window` in both `parse_command` and `WorkspaceRuntime`). Blood-only:
  no `capabilities` field is added to `ctl status`, zero `config.toml` changes, and `root_usage` /
  `root_help` stay unchanged (only `COMMAND_USAGE` and `ctl_help` are extended).
- **Global last-used-window toggle `focus recent --global` (`#1099`):** adds `spaceman ctl focus
  recent --global` (plus `[shortcuts.bindings]` support and an unbound `Last used window (all
  workspaces)` row in Settings > Shortcuts right after `Last used window`, with no default chord) to
  toggle between the two most recently focused managed windows across all enabled, in-scope
  workspaces and displays (reusing `WindowMru`, `focus_target_tile_from` for visible and pinned
  windows, and `switch_target` for hidden workspaces; jumping to the most recent live MRU entry when
  no visible managed window is focused, such as on an empty workspace, and probing MRU entries
  lazily while skipping hidden workspaces whose switch already failed in the same call). Intentionally
  omitted from `is_user_switch_input` so same-workspace focus failures do not show a workspace-switch
  HUD toast. Blood-only: zero
  `config.toml` schema changes, and `root_usage` / `root_help` / `config_help` stay unchanged (only
  the `control` and `shortcuts` `COMMAND_USAGE` constants and `ctl_help` are extended). Users who
  bind `focus recent --global` and later
  downgrade to Rust `0.3.11` must remove that binding from `[shortcuts.bindings]`.
