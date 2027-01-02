# Blood Spaceman

Clean-sheet rewrite of Spaceman in [Blood](https://github.com/anomalyco/blood) (`v0.0.27`) with
native AppKit and Accessibility (AX) integration for macOS 15+ on Apple silicon.

> **This is the `blood` branch (beta).** Looking for Rust Spaceman? See the
> [`dev` branch](https://github.com/anomalyco/spaceman/tree/dev). Beta downloads and status live at
> [anoma.ly/spaceman/blood](https://anoma.ly/spaceman/blood/).

> **Before running:** disable other tiling window managers (such as AeroSpace, yabai, or Amethyst)
> so they do not fight over window frames, and keep Spaceman's Application Support directory intact
> while windows are parked (it holds `parked-windows.json` recovery frames).

Based on frozen Rust oracle `anomalyco/spaceman` `611e2519` (`0.3.11`), plus intentionally ported
upstream fixes through `#1042` (`0b2df7cf`) and selected later fixes (see `docs/plan.md` section 7).

## Build from Source

### macOS (15+, Apple silicon)

Requires Xcode 26+ (for compiling `AppIcon.icon`).

```sh
# 1. Download and SHA-256-verify Blood v0.0.27 into .toolchain/blood-0.0.27/
scripts/install-toolchain.sh

# 2. Build the isolated dev bundle (out/SpacemanDev.app, ad-hoc signed by default)
scripts/build-macos.sh --dev

# 3. Run type-check and the full workspace test suite (including native macOS tests)
scripts/build-macos.sh --test -- --all-reaching

# 4. Build a release bundle (out/Spaceman.app + out/spaceman-dev)
#    Uses the first Developer ID Application in Keychain (or SPACEMAN_CODESIGN_IDENTITY).
#    Set SPACEMAN_RELEASE_UNSIGNED=1 to skip signing.
scripts/build-macos.sh --release
```

Set `SPACEMAN_DEV_CODESIGN_IDENTITY` to a local self-signed certificate when building `--dev` if
you want macOS Accessibility (TCC) grants to persist across rebuilds.

### Linux (`x86_64` / `arm64`)

The pure core, config, store, runtime, control, and CLI compile and test on Linux with all
`spaceman_mac_*` symbols stripped.

```sh
scripts/install-toolchain.sh
SPACEMAN_ALLOW_NO_ORACLE=1 scripts/check.sh all

# Full gate including differential replay and CLI parity against a Rust oracle binary
SPACEMAN_ORACLE=/path/to/oracle/spaceman scripts/check.sh all
```

## Workspace Layout

`workspace.blood` defines 10 members (6 `spaceman*` packages, 1 vendored `release` package, and 3
apps) pinned to `toolchain: "0.0.27"`, with 6 locked dependencies from `anomalyco/blood` `v0.0.27`
in `package.lock` (`diff`, `regex`, `semver`, `toml`, plus `test_only` `verify` and `zip`).

### Packages

| Package | Path | `caps` | Role |
| --- | --- | --- | --- |
| `spaceman` | `pkg/spaceman` | `[]` | Pure domain core: geometry, model, observation, reconciliation, layout tree, engine, workspace/window state, input specs, onboarding, switcher, journal/doctor, JSON, and replay. |
| `spaceman.config` | `pkg/spaceman/config` | `[]` | Strict TOML v1 config parser, validator, rule matcher, labs, launch config, and comment-preserving CST editor (depends on `toml`). |
| `spaceman.store` | `pkg/spaceman/store` | `[.Fs, .Env, .Clock]` | Durable atomic persistence (`SyncMode.Ordered`), `parked-windows.json` recovery/salvage, config locking/paths, `window-memory.json`, rotating journal, and `agent.log`. |
| `spaceman.runtime` | `pkg/spaceman/runtime` | `[]` | Pure, deterministic `WorkspaceRuntime` and main-thread `AppLoop` state machines, `Backend` and `LoopHost` seams, and sealed linear parking tokens. |
| `spaceman.control` | `pkg/spaceman/control` | `[.Fs, .Env, .Net, .Clock]` | Local Unix-domain `control.sock` and `control.lock` (mode `0600`), bounded 4 KiB newline-framed requests, and `std.sys.Poll` multiplexing (`test_caps: [.Scheduler]`). |
| `spaceman.macos` | `pkg/spaceman/macos` | `[]` | Sole `ffi:` / `extern service` boundary (`spaceman_mac_*`): `Host`, `Platform`, `SMW1` wire codecs, and 32 ARC Objective-C `.m` files under `mac/` (including `mac/settings/`). |
| `release` | `vendor/release` | `[.Clock, .Fs, .Process, .Random]` | Vendored zero-FFI Release v1 client (manifest/decision, archive/ZIP audit, `codesign` verification, atomic `std.sys.Fs.exchange` promotion; `test_caps: [.Env]`). |

`spaceman.control` declares `.Net` solely because `std.sys.Unix` and `std.sys.Net.shutdown_write`
require `Cap.Net` in Blood `v0.0.27` (see `docs/blood-gaps.md`).

### Apps and Support Files

- `apps/spaceman-cli` (`caps: [.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Random]`,
  `test_caps: [.Scheduler]`): `spaceman` CLI (`replay`, `config`, `rules`, `workspaces`,
  `config-check`, `doctor`, and macOS-only live `ctl` and diagnostic commands) with oracle
  grammar/help parity, `--json`, raw `OsPath` handling, stamped `CFBundleShortVersionString`
  reporting in `--version` / `--help`, and clean `EPIPE` exit `0`.
- `apps/spaceman-agent` (`caps: [.Env, .Fs, .Net, .Stdio, .Process, .Clock, .Scheduler, .Random]`):
  thin macOS daemon host wiring `spaceman.runtime`, `spaceman.macos`, `spaceman.store`,
  `spaceman.control`, and `release` into `spaceman-agent` (zero `ffi:`, zero `extern service`,
  zero `std.Unsafe`).
- `apps/spaceman-dev` (`caps: [.Env, .Fs, .Stdio, .Process, .Clock, .Random]`): pure-Blood dev
  tooling binary (`spaceman-dev`) with zero `spaceman.*` dependencies (links `vendor/release` for
  `check-version`), providing `canon`, `lint-filter`, `check-version`, `exchange` (atomic
  `std.sys.Fs.exchange`), `parity-replay` (curated cases, 100-seed randomized campaign, error-code
  parity, non-UTF-8 `OsPath`, `EPIPE`, and red-witness mutation check), and `parity-cli`
  (differential CLI harness comparing the frozen Rust oracle and Blood `spaceman` inside isolated
  per-case `HOME`, `SPACEMAN_APPLICATION_SUPPORT`, and `SPACEMAN_CONFIG` directories).
- `app/Info.plist`: bundle metadata (`LSUIElement`, `LSMinimumSystemVersion` `15.0`).
- `config.example.toml`: documented example configuration (verbatim from `dev`).
- `fixtures/`: verbatim fixtures from oracle `611e2519` (`ghostty-tab-replacement.json`,
  `config.example.toml`, `release-protocol/*`).

## Safety and Architecture Highlights

- **Sealed linear parking tokens:** `ParkPermit` and `PendingUnpark` in
  `pkg/spaceman/runtime/parking/permit.blood` enforce the durability invariant at compile time.
  A window cannot be moved off-screen via `Backend.set_parked_position` until its recovery frame is
  durably persisted, and a removed entry cannot be silently dropped without persisting removal or
  rolling back in memory. `spaceman-dev canon` restricts token literals and
  `ParkPermit.into_write` to their owning boundaries.
- **Synchronous `parked-windows.json`:** `Backend.Live.persist_parked` writes
  `parked-windows.json` synchronously before any off-screen move. It never passes through the
  async, coalesced `StateWriter`, which handles only advisory `workspace-state.json` and
  mode-`0600` `window-memory.json`.
- **Static thread confinement (`MainNative` vs `WorkerNative`):** `MainNative` is non-shareable and
  backs `Host` / `Host.Live`, so Blood statically forbids calling AppKit, Carbon hotkey, TIS, or
  overlay operations from `fork` tasks. `WorkerNative` is `shareable` and backs `Platform` /
  `Platform.Live` for thread-safe observation, window writes, focus, tabs, and wakeup. Every native
  call site is guarded with `std.os.target() is .MacOs` so Linux builds strip all `spaceman_mac_*`
  symbols cleanly.
- **`SMW1` binary wire and sensitive-buffer wiping:** Blood and Objective-C communicate over a
  bounds-checked little-endian `SMW1` envelope (8-byte header, length-prefixed UTF-8, 64 MiB max
  reply) with zero C-to-Blood callbacks. Sensitive observation and rule-probe buffers are wiped
  with `memset_s` on the C side (including the TLS pending-reply slot on copy, overwrite, and
  thread exit) and `std.mem.volatile_zero` on the Blood side.
- **Lean native surface, zero `std.Unsafe`, zero `pkg/ui`:** `pkg/spaceman/macos/mac/` contains 32
  ARC Objective-C `.m` files (including `mac/overlay_draw.m` and `mac/settings/`) compiled with
  `-std=gnu11 -fobjc-arc -O2 -Wall -Wextra -Werror`. The entire workspace uses zero `std.Unsafe`
  and has zero dependency on `pkg/ui`.
- **Strict title/document privacy:** `ObservedWindow.title` and `ObservedWindow.document` stay in
  memory solely for local rule matching and mode-`0600` `window-memory.json`. They never enter
  `std.Show`, logs, `doctor`, HUD/overlay/status UI, fixtures, snapshots, or control responses.
- **Dev-bundle isolation:** `SpacemanDev.app` uses bundle ID `anomaly.spaceman.blood-dev` and URL
  scheme `spaceman-dev`. Both `spaceman-agent` and `SpacemanDev.app/Contents/MacOS/spaceman` share
  `spaceman.store.resolve_dev_paths` (including when the CLI is invoked through a symlink), default
  to `$HOME/Library/Application Support/Spaceman-blood-dev`, and refuse to run (exit `2`) if the
  effective Application Support or `config.toml` path resolves to or inside the live
  `$HOME/Library/Application Support/Spaceman` directory, or if `HOME` is missing/empty when
  checking an override (the dev CLI exits `2` on any missing/empty `HOME` for stateful commands;
  `spaceman-agent` exits `1` when `HOME` is missing with no overrides). (Unbundled
  and `anomaly.spaceman` CLIs are unchanged.)

## Scope and Status

All planned features, including every previously deferred Wave 5 item, are now shipped in Blood
Spaceman. Daily-driver tiling, workspaces, multi-display routing, reconciliation, parking/recovery,
modal rescue, scratchpad, drag/resize, tab detach, hotkeys, Option-click guard, swipe switching,
interactive swipe picker (`swipe_scrub`), HUD, window overlay, drag outline, Ghost Slots, Focus
Border and Dim Inactive Displays, Cmd+Tab Desk Switcher, menu bar status item, Accessibility
permission guide, four-step Setup Tour / onboarding wizard, native lazily-loaded Settings window
(General, Layout, Workspaces, Rules, Shortcuts, Activity, Labs, and Cmd+K search, with
comment-preserving `config.toml` edits and live shortcut recording), `spaceman://` deep links, login
item, `control.sock`, and the `spaceman` CLI are implemented. The in-app Release v1 auto-updater is
wired for stamped builds with in-app update-channel switching in Settings > General; unstamped and
local/dev builds remain source-build disabled.

Previously deferred features now shipped (none remain deferred):

- **Ghost Slots:** native launch-reservation overlay (`pkg/spaceman/macos/mac/ghost_overlay.m`,
  `SM_WIRE_GHOST_OVERLAY = 15`, `SM_PREVIEW_GHOST_SLOTS = 8`).
- **Focus Border and Dim Inactive Displays:** native overlays
  (`pkg/spaceman/macos/mac/focus_overlay.m`, `SM_WIRE_FOCUS_CUES = 16`,
  `SM_PREVIEW_FOCUS_BORDER = 9`, `SM_PREVIEW_FOCUS_DIM = 10`), enabled in Settings > Labs under
  Focus.
- **Interactive swipe picker (`swipe_scrub`):** enabled in Settings > Labs under Switching
  (pure-Blood spec in `pkg/spaceman/input/scrub.blood`).
- **In-app update-channel switching:** available in Settings > General; `config.toml` and the CLI
  stay strictly `stable` | `dev` for backward compatibility, and `beta`-stamped builds stay on
  `beta` unless a version-matched mode-`0600` `updates/beta-channel-override` marker matches an
  explicit `update_channel` (updated when switching in Settings or via `spaceman config set` /
  `reset update_channel` on a `beta`-stamped `anomaly.spaceman` bundle editing the active
  Application Support `config.toml`, and cleared on cross-channel apply), so leftover Rust channel
  settings are ignored; cross-channel switches require explicit confirmation.
- **Four-step Setup Tour / onboarding wizard:** `pkg/spaceman/onboarding.blood` +
  `pkg/spaceman/onboarding/`, `pkg/spaceman/macos/mac/onboarding.m`, and
  `pkg/spaceman/macos/mac/onboarding_stage.m` (`SM_WIRE_ONBOARDING = 17`,
  `SM_EVENT_ONBOARDING_ACTION = 9`, `SM_PREVIEW_ONBOARDING = 11`), also accessible from the
  Settings > General "Setup tour" row.
- **Cmd+Tab Desk Switcher:** `[labs] command_tab` (`pkg/spaceman/switcher.blood`,
  `pkg/spaceman/macos/mac/command_tab.m`, `pkg/spaceman/macos/mac/switcher.m`,
  `pkg/spaceman/macos/mac/switcher_draw.m`, `SM_WIRE_SWITCHER = 18`,
  `SM_EVENT_SWITCHER_ACTION = 10`, `SM_EVENT_COMMAND_TAB = 11`, `SM_PREVIEW_SWITCHER = 12`),
  guarded by `--symbolic-hotkey-watchdog` (alongside `ctl restore-command-tab` and
  `symbolic_cmd_tab_override` status reporting in `doctor`), enabled in Settings > Labs under
  Switching.

Verified gate results:

- **macOS tests (`--all-reaching`):** 2,447 passed (0 failed, 0 skipped, 0 refused).
- **Linux differential parity:** `120/120` replay (100 byte-identical), `200/200` CLI (197
  byte-identical, 3 allowlisted non-exact).
- **`blood lint`:** 0 findings.

Intentional additions and visual polish over the oracle:

- `pkg/spaceman/macos/mac/status_item.m` clips inner tile strokes to the inset rounded monitor
  outline.
- The native Settings window uses a matte graphite and light palette (auto Dark/Light), keeps
  Activity directly in the sidebar, and opens when reopening an already-running `Spaceman.app`
  (`applicationShouldHandleReopen:`).
- Adding a title-filtered rule inserts it directly ahead of that app's app-wide rule instead of
  pushing the app-wide rule past unrelated title-only rules.
- `spaceman ctl restart --keep-parked` flushes state and exits without unparking hidden windows
  (reporting any open Settings pane) so callers can swap signed bundles with zero window flicker;
  resuming saved workspace state with parked windows also holds back a still-focused parked window
  on the first focus report so restarting on an empty workspace stays put. Plain `restart`, `quit`,
  `ctl --help`, and `COMMAND_USAGE` keep exact oracle behavior and text.
- In Settings > Rules, routed rules also expose `Move to workspace` in their context menu, and
  clicking a tile's `+N` overflow chip opens a menu to inspect or edit the hidden rules.

## Scripts

- `scripts/install-toolchain.sh`: downloads and SHA-256-verifies Blood `v0.0.27` into
  `.toolchain/blood-0.0.27/` for macOS `arm64`, Linux `x86_64`, and Linux `arm64` (`--force`,
  `--tarball`, `--print-bin`).
- `scripts/check.sh`: portable runner (`all | check | canon | lint | test | build | parity`). Runs
  `blood check`, `spaceman-dev canon .`, `blood lint --json pkg apps` filtered by
  `spaceman-dev lint-filter` (0 findings), `blood test --all-reaching`, builds `spaceman` and
  `spaceman-agent`, runs CLI smoke checks on `config.example.toml` and the
  `fixtures/ghostty-tab-replacement.json` SHA-256, and runs differential parity against
  `SPACEMAN_ORACLE` (required for `all` and `parity` unless `SPACEMAN_ALLOW_NO_ORACLE=1` is set).
  Set `SPACEMAN_CANON_PRIVATE_PATTERNS` to pass an optional out-of-repo file of extra ASCII regex
  patterns to `canon`.
- `scripts/build-macos.sh`: portable macOS build, test, offscreen 2x PNG preview, and signing
  script (`--dev | --release | --tools | --test | --previews | --sign-only`). Supports
  `SPACEMAN_DEV_CODESIGN_IDENTITY` (default `-`), `SPACEMAN_CODESIGN_IDENTITY` (default: first
  Developer ID Application in Keychain), `SPACEMAN_RELEASE_UNSIGNED=1`, and release stamping via
  `SPACEMAN_RELEASE_CHANNEL`, `SPACEMAN_RELEASE_VERSION`, and `SPACEMAN_BUILD_NUMBER` (validated
  via `spaceman-dev check-version`).
- `scripts/canon-check.sh`: thin wrapper invoking `out/spaceman-dev canon` (exits `1` if missing
  or stale relative to `package.lock`, `apps/spaceman-dev`, or `vendor/release`; rebuild with
  `scripts/build-macos.sh --tools` or run `scripts/check.sh canon`). `blood lint` enforces the
  `pub` lexicon rules in `blood-lint.json`, while `spaceman-dev canon` enforces the remaining
  static syntax, folder-shape, sealed `ParkPermit`/`PendingUnpark` boundary, zero-FFI/zero-unsafe,
  zero-Python, privacy, and typography checks across `pkg`, `apps`, `docs`, `scripts`, `app`,
  `.github`, `vendor` (safety-only outside `testdata/`), `AGENTS.md`, `README.md`, `SECURITY.md`,
  `workspace.blood`, and `config.example.toml` (private references only).
- `scripts/validate-release.sh`: validates release metadata, unsigned bundles, and signed/notarized
  ZIP artifacts (`--metadata-only`, `--unsigned <bundle>`, or `<bundle> <zip>`).

## Docs

- `AGENTS.md`: contributor guide, Blood `v0.0.27` canon, invariants, and verification commands.
- `SECURITY.md`: security policy and vulnerability reporting.
- `docs/plan.md`: exact oracle LOC/feature/macOS API map, phased rewrite plan, and intentional
  post-oracle alignments and divergences.
- `docs/interface.md`: package boundaries, capability budget, service seams, linear parking
  contract, `SMW1` wire format, and dev-bundle isolation.
- `docs/blood-gaps.md`: verified `anomalyco/blood` `v0.0.27` language, `std`, `pkg`, and toolchain
  gaps and dispositions.
- `vendor/release/README.md`: vendored Release v1 client provenance, API, and usage.

## License

[MIT](LICENSE)
