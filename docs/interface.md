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
| `spaceman-cli` | `apps/spaceman-cli` | `[.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Random]` | `[.Scheduler]` | `allow_ffi: true` on `spaceman.macos` | all 6 `spaceman*` packages, `release` (`is_version` only; `v0.0.26` requires granting its declared caps) | `toml` (`.Blood`) |
| `spaceman-agent` | `apps/spaceman-agent` | `[.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Scheduler, .Random]` | none | `allow_ffi: true` on `spaceman.macos` | all 6 `spaceman*` packages, `release` | none (`zip` in `test_deps`) |
| `spaceman-dev` | `apps/spaceman-dev` | `[.Env, .Fs, .Stdio, .Process, .Clock, .Random]` | none | `allow_ffi: true` on `diff` (cdylib export only) | `release` (`is_version` only; `v0.0.26` requires granting its declared caps) | `toml`, `regex`, `diff` (`.Blood`) |

Capability and FFI notes:

- `spaceman.control` declares `.Net` solely because `std.sys.Unix` and `std.sys.Net.shutdown_write`
  map to `Cap.Net` in Blood `v0.0.26` (see `docs/blood-gaps.md`). Both `spaceman-cli` and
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
  item, UI publish callbacks, `open_settings` / `open_target`, updater status (Release v1 for
  stamped builds; source-build disabled when unstamped), and termination coordination.
- **`Host` (backed by non-shareable `MainNative`):** main-thread-only AppKit lifecycle and run loop
  (`app_init`, `pump`, `poll_events`, suspended `kAEQuitApplication` termination replies,
  `force_exit`, `bundle_id`, `bundle_path`, `bundle_info_string` (plus the `spaceman.macos.stamped_bundle_version` helper),
  `path_writable`, `os_version`, `redirect_stderr`, `open_url`, `open_file`, `reveal_file`,
  `motion_policy`, stop signals), display `outputs`, AX event monitor, Carbon hotkey registration,
  TIS keyboard layout, key tap, Option-click guard, swipe monitor, UI surfaces (status item, HUD,
  window overlay, drag outline, permission guide, and the lazily-loaded Settings window via
  `apply_settings`), and
  offscreen PNG preview rendering. Because `MainNative` is non-shareable, Blood statically forbids
  calling `Host` from any `fork` task.
- **`Platform` (backed by `shareable` `WorkerNative`):** thread-safe macOS service usable from the
  main thread, `fork` workers, and `spaceman-cli`. Covers `wake_main`, monotonic clock/sleep,
  cancellation, Accessibility trust, display/lock/Space state, `secure_input`, symbolic Cmd+Tab
  recovery and inspection (`restore_command_tab`, `command_tab_enabled`), process liveness
  (`is_process_running` for `AppInstanceId` and `process_alive` for PID checks such as `doctor`'s
  `symbolic_cmd_tab_override` watchdog status), `launch_application`, `SMAppService` login item,
  observation and WindowServer queries (including `snapshot_in_output` and `window_rule_probe`),
  pointer/input reads, window writes (including `set_parked_position`), focus/raise/warp, and tab
  detachment.

Because `priv` dotted companions are file-local in Blood `v0.0.26`, shared test layers such as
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
  `window-memory.json`.
- **Synchronous `CGEventTap` parity:** `ScrollSuppressor` (`pkg/spaceman/input/suppress.blood`) and
  `OptionClickContext.should_strip_option` (`pkg/spaceman/input/option_click.blood`) stay as
  pure-Blood reference specs; their synchronous C counterparts in `mac/swipes.m` and `mac/input.m`
  are checked in lockstep by `pkg/spaceman/macos/native_tests.blood`.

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
  and non-blocking `std.sys.Poll` multiplexing.

## Module Overview

- **`pkg/spaceman` (`namespace spaceman`):** top-level `action`, `choices`, `deep_link`,
  `defaults`, `disposition`, `engine` (+ `engine/`), `geometry`, `json`, `model`, `navigation`,
  `observation`, `reconcile`, `replay`, `scratchpad`, `spacing`, `text`, `time`, `workspace`
  (+ `workspace/`), plus plain subfolders `input/`, `journal/`, `layout/`, `observe/`, and
  `window/` sharing `namespace spaceman`.
- **`pkg/spaceman/config` (`namespace spaceman.config`):** `config`, `comments`, `edit` (+ `edit/`), `labs`,
  `launch`.
- **`pkg/spaceman/store` (`namespace spaceman.store`):** `agent_log`, `atomic`, `config`,
  `journal`, `parked`, `paths`, `state`.
- **`pkg/spaceman/runtime` (`namespace spaceman.runtime`):** `runtime`, `backend`, `types`, `ui`,
  `arrange`, `commands` (+ `commands/`), `core/`, `cycle` (+ `cycle/`), `detach_tab`, `displays`,
  `focus` (+ `focus/`), `hud_event`, `input`, `journal`, `memory`, `move_workspace`, `parking`
  (+ `parking/`), `pins`, `scratchpad`, `space_transition`, `switching` (+ `switching/`),
  `window_overlay`, and `app_loop` (+ `app_loop/`).
- **`pkg/spaceman/control` (`namespace spaceman.control`):** `protocol`, `client`, `server`.
- **`pkg/spaceman/macos` (`namespace spaceman.macos`):** `abi`, `error`, `events`, `host`, `hud`,
  `observe`, `permission_guide`, `platform`, `present`, `settings`, `status_item`, `swipe_gate`,
  `wire`, plus `mac/` (25 ARC Objective-C `.m` files including `mac/overlay_draw.m` and
  `mac/settings.m` + `mac/settings/`, and shared headers).
- **`apps/spaceman-cli` (`namespace spaceman_cli`):** `main`, `arguments`, `config`, `ctl`,
  `document`, `help`, `live`, `merge`, `outcome`, `rules`, `workspaces`.
- **`apps/spaceman-agent` (`namespace spaceman_agent`):** `main`, `backend`, `control_task`,
  `input_port`, `loop_host`, `paths`, `preview`, `settings` (+ `settings/`), `state_writer`,
  `updater` (+ `updater/`), `worker`.
- **`apps/spaceman-dev` (`namespace spaceman_dev`):** `main`, `canon`, `cli` (+ `cli/`), `harness`,
  `lint`, `replay`.
