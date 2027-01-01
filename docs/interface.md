# Blood Spaceman: Package Boundaries and Contracts

## Package Graph (Strictly Acyclic)

| Member | Path | `caps` | `test_caps` | FFI | Workspace deps | External deps |
| --- | --- | --- | --- | --- | --- | --- |
| `spaceman` | `pkg/spaceman` | `[]` | none | none | none | none (`verify` in `test_deps`) |
| `spaceman.config` | `pkg/spaceman/config` | `[]` | none | none | `spaceman` | `toml` (`.Blood`); `verify` in `test_deps` |
| `spaceman.store` | `pkg/spaceman/store` | `[.Fs, .Env, .Clock]` | none | none | `spaceman`, `spaceman.config` | none (`verify` in `test_deps`) |
| `spaceman.runtime` | `pkg/spaceman/runtime` | `[]` | none | none | `spaceman`, `spaceman.config` | none (`verify` in `test_deps`) |
| `spaceman.control` | `pkg/spaceman/control` | `[.Fs, .Env, .Net, .Clock]` | `[.Scheduler]` | none | `spaceman`, `spaceman.store` | none (`verify` in `test_deps`) |
| `spaceman.macos` | `pkg/spaceman/macos` | `[]` | none | **sole FFI boundary** (`spaceman_mac_*`) | `spaceman`, `spaceman.runtime` | none (`verify` in `test_deps`; 11 Apple frameworks via `ffi.macos`) |
| `release` | `vendor/release` | `[.Clock, .Fs, .Process, .Random]` | `[.Env]` | none | none | `semver` (`.Blood`) |
| `spaceman-cli` | `apps/spaceman-cli` | `[.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Random]` | `[.Scheduler]` | `allow_ffi: true` on `spaceman.macos` | all 6 `spaceman*` packages, `release` (`is_version` only; `v0.0.27` requires granting its declared caps) | `toml` (`.Blood`) |
| `spaceman-agent` | `apps/spaceman-agent` | `[.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Scheduler, .Random]` | none | `allow_ffi: true` on `spaceman.macos` | all 6 `spaceman*` packages, `release` | none (`zip` in `test_deps`) |
| `spaceman-dev` | `apps/spaceman-dev` | `[.Env, .Fs, .Stdio, .Process, .Clock, .Random]` | none | `allow_ffi: true` on `diff` (cdylib export only) | `release` (`is_version` only; `v0.0.27` requires granting its declared caps) | `toml`, `regex`, `diff` (`.Blood`) |

Capability and FFI notes:

- `spaceman.control` declares `.Net` solely because `std.sys.Unix` and `std.sys.Net.shutdown_write`
  map to `Cap.Net` in Blood `v0.0.27` (see `docs/blood-gaps.md`). Both `spaceman-cli` and
  `spaceman-agent` inherit `.Net` to link `spaceman.control`.
- `spaceman.macos` is the only package permitted to declare `ffi:` or `extern service`. It declares
  `caps: []`, zero `std.Unsafe`, zero C-to-Blood callbacks, and zero `pkg/ui` or `pkg/objc`
  dependency. On non-macOS targets, `ffi.macos` is not compiled or linked, and every `MainNative` /
  `WorkerNative` / `TestNative` call site is guarded directly with `std.os.target() is .MacOs` so
  Linux builds strip all `spaceman_mac_*` symbols.
- Native test hooks live in `pkg/spaceman/macos/mac/spaceman_mac_test.h` (hidden `SM_TEST_HOOK`) and
  are bound only through `priv shareable extern service TestNative` in
  `pkg/spaceman/macos/native_tests.blood` (auto-discovered test batch). `spaceman-dev canon` forbids
  referencing them from production code, and `scripts/build-macos.sh` fails release builds if
  `/usr/bin/nm` reports any retained test-hook symbol.
- None of `apps/spaceman-cli`, `apps/spaceman-agent`, or `apps/spaceman-dev` declares `ffi:`,
  `extern service`, or `std.Unsafe`. `spaceman-cli` and `spaceman-agent` grant `allow_ffi: true` on
  `Dep { name: "spaceman.macos" }` to provide its layers. `spaceman-dev` stays independent of all
  `spaceman.*` packages and grants `allow_ffi: true` (plus 10 `allow_callbacks`) on `diff` solely
  because `pkg/diff` bundles its exported C11 cdylib ABI in `package.blood`.
- `vendor/release` is vendored from `anomalyco/hex@blood` (pinned revision in `vendor/release/README.md`)
  and migrated to zero-FFI `std.sys.Fs` (removing `ffi:`, `DarwinSys`, `std.sys.FsSys`, and
  `std.os.Libc`, with `release.SystemDarwin` backed by `std.sys.Fs.exchange`, plus
  `std.BTreeSet` for untrusted keys, `pkg/semver` reuse, and channel-bound `Download` matching), so
  `pkg/spaceman/macos` remains the sole FFI boundary and `spaceman-agent` needs no `allow_ffi: true`
  on `release`.

## Key Design Improvements Over the Rust Layout

1. **Zero `macos` types in the runtime seam:** `DisplayOutputs`, `ApplyOutcome`, `ApplyResult`,
   `WindowAccessError`, `ModalWindowCandidate`, `WindowRuleProbe`, `RecentInput`, and
   `TabDetachResult` live in `spaceman.runtime` (`caps: []`), so `WorkspaceRuntime`, `AppLoop`, and
   the full runtime test suite compile and run deterministically on Linux against `Backend.Memory`
   and `LoopHost.Memory`.
2. **Acyclic core:** `LayoutMode` and `DispositionPatch` live in `spaceman`, breaking Rust's
   `config <-> defaults`, `config <-> workspace`, and `layout_tree <-> config` cycles.
3. **Deterministic collections by default:** `Model.continuity` and `ReconciliationEvidence` use
   `std.BTreeMap` / `std.BTreeSet` (sorted, HashDoS-safe, `Eq` + `Show` derived), eliminating
   `HashSet` order noise in `BindingState.Unresolved.candidates`.
4. **`Copy` value IDs:** `AppInstanceId` (16 B), `PhysicalWindowId` (24 B), `SlotId` (8 B),
   `WorkspaceId` (1 B, sealed `priv raw: u8` in `1..=106`), `Rect` (16 B), `Spacing` (28 B),
   `spaceman.Settings` (<= 64 B), and `NavigationTile` (64 B) are all `@derive(Copy)` (distinct
   from the `spaceman.macos.SettingsWindow.*` view-model types).
5. **Privacy by construction:** `ObservedWindow` does not derive `Show` or `std.Json`; its manual
   `std.Show` and `write_json` / `from_json_str` omit `title` and `document`.
6. **No trailing `bool` flags:** e.g. `DispositionPatch.from_traits(WindowTraits { resizable, tiled })`
   replaces `DispositionPatch::traits(bool, bool)`, and `ToggleState` / `CancelPolicy` replace
   boolean toggles across runtime and macOS services.

## Service Seams and Threading

| Service | Defined in | Shareable | Live layer | Test layer |
| --- | --- | --- | --- | --- |
| `InputPort` | `pkg/spaceman/input/supervisor.blood` | no | `InputPort.Live` (`apps/spaceman-agent/input_port.blood`) | `InputPort.Memory`, `AppLoopInputPort.Memory` |
| `Backend` | `pkg/spaceman/runtime/backend.blood` | no | `Backend.Live` (`apps/spaceman-agent/backend.blood`) | `Backend.Memory` + `Backend.TestControl` |
| `LoopHost` | `pkg/spaceman/runtime/app_loop/host.blood` | no | `LoopHost.Live` (`apps/spaceman-agent/loop_host.blood`) | `LoopHost.Memory` + `LoopHost.TestControl` |
| `Host` | `pkg/spaceman/macos/host.blood` | no (main thread only) | `Host.Live` (needs `MainNative`, `WorkerNative`) | guarded no-op/unsupported off macOS |
| `Platform` | `pkg/spaceman/macos/platform.blood` | **yes** (`shareable`) | `Platform.Live` (needs `WorkerNative`) | guarded no-op/unsupported off macOS |

- **`Backend`:** abstract host OS and persistence seam consumed by `WorkspaceRuntime` on the worker
  task. Covers clock/cancellation/logging, observation and liveness, window writes (including
  `set_parked_position(move permit: ParkPermit)`), focus/Spaces/session reads, focus/tab/app/pointer
  actions, and persistence (`persist_parked`, `persist_workspace_state`, `persist_window_memory`,
  `persist_workspace_monitor`, `journal`, `flush_state`). Startup loading stays in
  `apps/spaceman-agent`.
- **`LoopHost`:** abstract main-thread seam consumed by `AppLoop` (alongside `spaceman.InputPort`).
  `AppLoop` never depends on `Backend`; it communicates with the worker strictly through
  `send_worker`, `try_recv_worker`, and `set_cancelled`. Covers action/control/probe queues, system
  reads and AX event flags, swipe/Option-click taps, `restore_command_tab`, permission guide, status
  item, UI publish callbacks, `open_settings` / `open_target` / `open_setup` / `open_arrange`,
  updater status (Release v1 for stamped builds with in-app channel switching; source-build
  disabled when unstamped), and termination coordination.
- **`Host` (backed by non-shareable `MainNative`):** main-thread-only AppKit lifecycle and run loop
  (`app_init`, `pump`, `poll_events`, suspended `kAEQuitApplication` termination replies,
  `force_exit`, `bundle_id`, `bundle_path`, `bundle_info_string` (plus the `spaceman.macos.stamped_bundle_version` helper),
  `path_writable`, `os_version`, `redirect_stderr`, `open_url`, `open_file`, `reveal_file`,
  `motion_policy`, stop signals), display `outputs`, AX event monitor, Carbon hotkey registration,
  TIS keyboard layout, key tap, Option-click guard, swipe monitor, Cmd+Tab symbolic-hotkey guard and
  watchdog (`arm_command_tab`, `disarm_command_tab`, `command_tab_watchdog_status`,
  `set_command_tab_tap`, `recover_command_tab`, `run_symbolic_hotkey_watchdog`), UI surfaces
  (status item, HUD, window overlay, drag outline, Ghost Slots via `apply_ghost_overlay`, Focus
  Border and Dim Inactive Displays via `apply_focus_cues`, permission guide, lazily-loaded Settings
  window via `apply_settings`, four-step Setup Tour via `apply_onboarding` and `onboarding_is_key`,
  and Cmd+Tab Desk Switcher via `apply_switcher`), and offscreen PNG preview rendering. Because
  `MainNative` is non-shareable, Blood statically forbids calling `Host` from any `fork` task.
- **`Platform` (backed by `shareable` `WorkerNative`):** thread-safe macOS service usable from the
  main thread, `fork` workers, and `spaceman-cli`. Covers `wake_main`, monotonic clock/sleep,
  cancellation, Accessibility trust, display/lock/Space state, `secure_input`, symbolic Cmd+Tab
  recovery and inspection (`restore_command_tab`, `command_tab_enabled`), process liveness
  (`is_process_running` for `AppInstanceId` and `process_alive` for PID checks such as `doctor`'s
  `symbolic_cmd_tab_override` watchdog status), `launch_application`, `SMAppService` login item,
  observation and WindowServer queries (including `snapshot_in_output` and `window_rule_probe`),
  pointer/input reads, window writes (including `set_parked_position`), focus/raise/warp, and tab
  detachment.

Because `priv` dotted companions are file-local in Blood `v0.0.27`, shared test layers such as
`Backend.Memory` / `Backend.TestControl` and `LoopHost.Memory` / `LoopHost.TestControl` are marked
`pub` strictly inside their package's auto-discovered `*_tests.blood` test batch.

## Sealed Linear Parking Contract (`ParkPermit` and `PendingUnpark`)

Defined in `pkg/spaceman/runtime/parking/permit.blood`:

- **`ParkPermit` (`pub linear struct`):** compile-time proof that a window's recovery frame is
  durably persisted in `parked-windows.json`. Issued only after `Backend.persist_parked` succeeds
  (or via `repark_permit` for a window already recorded in `ParkTable`). Must be consumed either by
  `Backend.set_parked_position` (which unpacks `ParkPermit.Write { window, target }` via
  `ParkPermit.into_write`) or by `discard_unmoved_permits` (which reverts unmoved entries in one
  durable write and rolls back memory on failure).
- **`PendingUnpark` (`priv linear struct`):** represents a `ParkTable` entry removed in memory via
  `stage_unpark` that must be consumed by `commit_unpark` or `commit_unparks`. If
  `Backend.persist_parked` fails, every staged record is restored into `ParkTable` as resting
  recovery data rather than being silently dropped.
- **Static enforcement:** `scripts/canon-check.sh` restricts `ParkPermit {` and `PendingUnpark {`
  struct literals strictly to `pkg/spaceman/runtime/parking/permit.blood`, and restricts
  `ParkPermit.into_write` to `permit.blood`, `backend_memory_tests.blood`, `pkg/spaceman/macos/`,
  and `apps/spaceman-agent/`.
- **Synchronous vs advisory writes:** `Backend.Live.persist_parked` writes `parked-windows.json`
  synchronously via `spaceman.store` (`SyncMode.Ordered` on both file and parent directory). It
  never passes through `StateWriter` (`apps/spaceman-agent/state_writer.blood`), which is an async,
  coalesced, latest-wins writer reserved for advisory `workspace-state.json` (`KeepExisting`) and
  `window-memory.json` (mode `0600` `OwnerOnly`).

## `SMW1` Binary Wire Format and Privacy

`pkg/spaceman/macos/wire.blood` and `pkg/spaceman/macos/mac/wire.h` (with message kinds in
`mac/spaceman_mac.h` and `abi.blood`) define the bounds-checked little-endian `SMW1` envelope:

- **Header:** 8 bytes (`SM_WIRE_MAGIC` `0x31574D53` = `"SMW1"` little-endian, `SM_WIRE_VERSION`
  `1`, and message kind). Decoders reject bad magic, unsupported version, unexpected kind,
  truncation, trailing bytes, invalid UTF-8, and invalid enum/boolean tags.
- **Strings and overflow:** strings are length-prefixed (`u32 byte_len + raw UTF-8`) so embedded
  NUL bytes never truncate. Replies larger than the caller's initial buffer spill into a
  per-thread (TLS) pending-reply slot on the C side and are fetched via `copy_pending`, capped at
  64 MiB (`WIRE_MAX_REPLY_BYTES`).
- **Sensitive-buffer wiping:** `SM_WIRE_OBSERVATION` (carries `title` and `document`) and
  `SM_WIRE_WINDOW_RULE_PROBE` (carries `title`) are wiped with `memset_s` on the C side (after
  copy, overwrite, or thread exit of the TLS slot) and with `std.mem.volatile_zero` (a safe
  intrinsic, zero `std.Unsafe`) on the Blood side immediately after decoding via `defer`.
  `SM_WIRE_SETTINGS` (kind `14`) carries only user-authored `config.toml` `[[rules]]` matchers
  (`title` and `title_contains`), never observed window titles, `AXDocument`, or
  `window-memory.json`. Likewise, `SM_WIRE_GHOST_OVERLAY` (`15`), `SM_WIRE_FOCUS_CUES` (`16`),
  `SM_WIRE_ONBOARDING` (`17`), and `SM_WIRE_SWITCHER` (`18`) never carry observed window titles or
  `AXDocument`.
- **Synchronous `CGEventTap` parity:** `ScrollSuppressor` (`pkg/spaceman/input/suppress.blood`) and
  `OptionClickContext.should_strip_option` (`pkg/spaceman/input/option_click.blood`) stay as
  pure-Blood reference specs; their synchronous C counterparts in `mac/swipes.m` and `mac/input.m`
  are checked in lockstep by `pkg/spaceman/macos/native_tests.blood`.

### `SMW1` Message Kinds (`SM_WIRE_*`)

| Kind | Constant | Direction | Notes |
| ---: | --- | --- | --- |
| 1 | `SM_WIRE_DISPLAYS` | C -> Blood | Display outputs and full screen bounds. |
| 2 | `SM_WIRE_OBSERVATION` | C -> Blood | Sensitive (`title`, `document`); wiped on both sides. |
| 3 | `SM_WIRE_WINDOW_FRAMES` | C -> Blood | WindowServer frame map. |
| 4 | `SM_WIRE_MODAL_CANDIDATES` | C -> Blood | Off-screen modal rescue candidates. |
| 5 | `SM_WIRE_WINDOW_OWNERS` | C -> Blood | Window-to-owner lookup and unresolved PIDs. |
| 6 | `SM_WIRE_WINDOW_RULE_PROBE` | C -> Blood | Sensitive (`title`); wiped on both sides. |
| 7 | `SM_WIRE_KEYBOARD_LAYOUT` | C -> Blood | TIS layout fingerprint or full key-output tables. |
| 8 | `SM_WIRE_SECURE_INPUT` | C -> Blood | Secure Input state and holder PID. |
| 9 | `SM_WIRE_STATUS_ITEM` | Blood -> C | Menu bar status item snapshot. |
| 10 | `SM_WIRE_HUD_COMMAND` | Blood -> C | Workspace HUD command (including `swipe_scrub`). |
| 11 | `SM_WIRE_WINDOW_OVERLAY` | Blood -> C | Window overlay state. |
| 12 | *(reserved)* | none | Permanently reserved; the event ring uses headerless frames. |
| 13 | `SM_WIRE_WINDOWS_AT_POINT` | C -> Blood | Ordered windows and frames under a point. |
| 14 | `SM_WIRE_SETTINGS` | Blood -> C | Settings window snapshot (user-authored `config.toml` matchers only). |
| 15 | `SM_WIRE_GHOST_OVERLAY` | Blood -> C | Ghost Slots launch-reservation overlay (`mac/ghost_overlay.m`). |
| 16 | `SM_WIRE_FOCUS_CUES` | Blood -> C | Focus Border and Dim Inactive Displays (`mac/focus_overlay.m`, up to 8 dimmed displays). |
| 17 | `SM_WIRE_ONBOARDING` | Blood -> C | Four-step Setup Tour window (`mac/onboarding.m`, `mac/onboarding_stage.m`). |
| 18 | `SM_WIRE_SWITCHER` | Blood -> C | Cmd+Tab Desk Switcher overlay (`mac/switcher.m`, `mac/switcher_draw.m`). |

### Framed Event-Ring Kinds (`SM_EVENT_*`)

`poll_events` returns headerless-envelope records framed as
`{ u16 kind, u16 flags, u32 len, u8 payload[len] }` (`SM_EVENT_HEADER_SIZE = 8`,
`SM_EVENT_MAX_PAYLOAD = 4096`, no `SMW1` header):

| Kind | Constant | Payload |
| ---: | --- | --- |
| 1 | `SM_EVENT_HOTKEY` | `u32 id` (dense 0-based registered index). |
| 2 | `SM_EVENT_KEY` | `u8 sub, u32 key_code, u32 modifiers`. |
| 3 | `SM_EVENT_TOUCH_REPORT` | `f64 at_sec, i32 ptr_x, i32 ptr_y, u8 flags, u8 began, u8 count (<= 16), { f64 x, f64 y, u64 id_hash }[]`. |
| 4 | `SM_EVENT_STATUS_ACTION` | `u8 cmd, u8 ws_raw`. |
| 5 | `SM_EVENT_OPEN_URL` | `str url`. |
| 6 | `SM_EVENT_HUD` | `u8 sub, u8 slot, u8 ws_raw, u8 val, f32 x, f32 y, opt_str bundle_id`. |
| 7 | `SM_EVENT_OVERLAY_ACTION` | `u8 cmd, win_id, u8 arg` (`ws_raw` or `SM_DIR_*`). |
| 8 | `SM_EVENT_SETTINGS_ACTION` | `u8 cmd` (`SM_SETTINGS_CMD_*`), cmd-specific LE fields. |
| 9 | `SM_EVENT_ONBOARDING_ACTION` | `u8 cmd`, cmd-specific LE fields. |
| 10 | `SM_EVENT_SWITCHER_ACTION` | `u8 cmd`, cmd-specific LE fields. |
| 11 | `SM_EVENT_COMMAND_TAB` | `u8 sub, u8 arg` (2 bytes, no `SMW1` header). |

### Offscreen Preview Scene IDs (`SM_PREVIEW_*`)

Rendered via `spaceman_mac_render_preview_png` (`mac/preview.m`, `scripts/build-macos.sh --previews`):

| ID | Constant | Surface |
| ---: | --- | --- |
| 1 | `SM_PREVIEW_STATUS_ITEM` | Menu bar status item. |
| 2 | `SM_PREVIEW_HUD` | Workspace HUD. |
| 3 | `SM_PREVIEW_WINDOW_OVERLAY` | Window overlay. |
| 4 | `SM_PREVIEW_DRAG_OUTLINE` | Drag outline. |
| 5 | `SM_PREVIEW_GUIDE_LEGACY` | Accessibility permission guide (legacy). |
| 6 | `SM_PREVIEW_GUIDE_PROTECTED` | Accessibility permission guide (protected). |
| 7 | `SM_PREVIEW_SETTINGS` | Settings window. |
| 8 | `SM_PREVIEW_GHOST_SLOTS` | Ghost Slots overlay. |
| 9 | `SM_PREVIEW_FOCUS_BORDER` | Focus Border overlay. |
| 10 | `SM_PREVIEW_FOCUS_DIM` | Dim Inactive Displays overlay. |
| 11 | `SM_PREVIEW_ONBOARDING` | Four-step Setup Tour window. |
| 12 | `SM_PREVIEW_SWITCHER` | Cmd+Tab Desk Switcher overlay. |

## `SpacemanDev.app` Isolation and Control Socket

- **Bundle flavors (`scripts/build-macos.sh`):**
  - `--dev` (default): `out/SpacemanDev.app`, bundle ID `anomaly.spaceman.blood-dev`, display name
    `Spaceman Dev`, URL scheme `spaceman-dev`, signed with `SPACEMAN_DEV_CODESIGN_IDENTITY`
    (defaults to ad-hoc `-`).
  - `--release`: `out/Spaceman.app`, bundle ID `anomaly.spaceman`, display name `Spaceman`, URL
    scheme `spaceman`, signed with Developer ID (unless `SPACEMAN_RELEASE_UNSIGNED=1`).
- **Startup path guard (`AgentPaths.resolve` in `apps/spaceman-agent/paths.blood`):** because
  `std.sys.Env` is non-shareable, `spaceman-agent` resolves `SPACEMAN_APPLICATION_SUPPORT`,
  `SPACEMAN_CONFIG`, `SPACEMAN_DISABLE_UPDATES`, `SPACEMAN_MANAGED_DISPLAY`, and `HOME` once on the
  main thread with strict UTF-8 validation. Only `bundle_id == "anomaly.spaceman"` defaults to
  `$HOME/Library/Application Support/Spaceman`. Any other bundle ID (including
  `anomaly.spaceman.blood-dev` and unbundled `""`) defaults to
  `$HOME/Library/Application Support/Spaceman-blood-dev` and fails with `.IsolationRefused`
  (exit `2`) via `spaceman.store.resolve_dev_paths` if `HOME` is missing/empty when an override is
  set, or if either effective destination (including symlinked default `Spaceman-blood-dev` or
  `config.toml`) matches or lies inside `$HOME/Library/Application Support/Spaceman`.
  `SpacemanDev.app/Contents/MacOS/spaceman` (resolved from the executable's `realpath` so symlinks
  onto `PATH` stay covered) shares `spaceman.store.resolve_dev_paths`, defaulting to
  `Spaceman-blood-dev` and refusing missing `HOME` or live `Spaceman` destinations with exit `2`;
  unbundled and `anomaly.spaceman` CLIs are unchanged.
- **Control socket (`pkg/spaceman/control`):** `control.sock` and `control.lock` live under the
  resolved Application Support directory at mode `0600` with bounded 4 KiB newline-framed requests
  and non-blocking `std.sys.Poll` multiplexing, keeping up to 4 one-shot clients separate from a
  bounded pool of up to 16 `ctl subscribe` streaming subscribers with coalesced latest-state
  writes. Direct socket subscribers must keep their write side open after `subscribe\n`;
  half-closing (`SHUT_WR`) or sending extra bytes closes the stream.
- **Distributed workspace-change notification (`pkg/spaceman/macos/mac/events.m`):**
  `Host.post_workspace_changed` posts a plist-safe, title-free, bundle-ID-free `WorkspaceChange` v1
  dictionary (`<= 16 KiB`, depth `<= 4`, no `NSNull`) on `NSDistributedNotificationCenter` with
  `deliverImmediately:YES` in the current user session only. The notification name is derived from
  the enclosing bundle ID (`anomaly.spaceman.workspace-changed` only for `anomaly.spaceman`,
  otherwise `anomaly.spaceman.blood-dev.workspace-changed`) so dev and unbundled runs never trigger
  a live listener.

## Module Overview

- **`pkg/spaceman` (`namespace spaceman`):** top-level `action`, `choices`, `deep_link`,
  `defaults`, `disposition`, `engine` (+ `engine/`), `geometry`, `json`, `model`, `navigation`,
  `observation`, `onboarding` (+ `onboarding/`), `reconcile`, `replay`, `scratchpad`, `spacing`,
  `switcher`, `text`, `time`, `workspace` (+ `workspace/`), plus plain subfolders `input/`,
  `journal/`, `layout/`, `observe/`, and `window/` sharing `namespace spaceman`.
- **`pkg/spaceman/config` (`namespace spaceman.config`):** `config`, `comments`, `edit` (+ `edit/`), `labs`,
  `launch`.
- **`pkg/spaceman/store` (`namespace spaceman.store`):** `agent_log`, `atomic`, `config`,
  `journal`, `parked`, `paths`, `state`.
- **`pkg/spaceman/runtime` (`namespace spaceman.runtime`):** `runtime`, `backend`, `types`, `ui`,
  `arrange`, `commands` (+ `commands/`), `core/`, `cycle` (+ `cycle/`), `detach_tab`, `displays`,
  `focus` (+ `focus/`), `hud_event`, `input`, `journal`, `memory`, `move_workspace`, `parking`
  (+ `parking/`), `pins`, `scratchpad`, `space_transition`, `switcher`, `switching`
  (+ `switching/`), `window_overlay`, and `app_loop` (+ `app_loop/`).
- **`pkg/spaceman/control` (`namespace spaceman.control`):** `protocol`, `client`, `server`.
- **`pkg/spaceman/macos` (`namespace spaceman.macos`):** `abi`, `command_tab`, `error`, `events`,
  `host`, `hud`, `observe`, `onboarding`, `permission_guide`, `platform`, `present`, `settings`,
  `status_item`, `swipe_gate`, `switcher`, `wire`, plus `mac/` (32 ARC Objective-C `.m` files
  including `mac/command_tab.m`, `mac/ghost_overlay.m`, `mac/focus_overlay.m`, `mac/onboarding.m`,
  `mac/onboarding_stage.m`, `mac/switcher.m`, `mac/switcher_draw.m`, `mac/overlay_draw.m`, and
  `mac/settings.m` + `mac/settings/`, and shared headers).
- **`apps/spaceman-cli` (`namespace spaceman_cli`):** `main`, `arguments`, `config`, `ctl`,
  `document`, `help`, `live`, `merge`, `outcome`, `rules`, `workspaces`.
- **`apps/spaceman-agent` (`namespace spaceman_agent`):** `main`, `backend`, `control_task`,
  `input_port`, `loop_host`, `onboarding`, `paths`, `preview`, `settings` (+ `settings/`),
  `state_writer`, `updater` (+ `updater/`), `worker`.
- **`apps/spaceman-dev` (`namespace spaceman_dev`):** `main`, `canon`, `cli` (+ `cli/`), `harness`,
  `lint`, `replay`.
