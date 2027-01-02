# Verified `anomalyco/blood` Gaps for Spaceman (`v0.0.27`)

Originally verified against `blood 0.0.22` (`#22a8a91f`), re-checked on `v0.0.23` (`f3fc22cb`) and
`v0.0.26` (`5e39bf1df33b6f948a10ad29dc8060682bf0233d`), and updated on upgrade to `blood 0.0.27`
(`#b574eb11` Linux x86_64, `#fcb6d629` macOS arm64, store vintage `#b6a0044a`, tag `v0.0.27`,
`635fdfc3b31d20361847ba01d5da6d3fd8193937`).

Checked on `v0.0.27`:
- Zero Spaceman `.blood` or Objective-C source edits were required (`blood rewrite --to 0.0.27 --from 0.0.26`
  updated only `workspace.blood`; its 4 `std.os.UnixPeer.pid` notes were all `std.sys.Process.pid()`
  calls). All 6 locked dependencies (`diff`, `regex`, `semver`, `toml`, `verify`, `zip`) moved to
  `refs/tags/v0.0.27`; `pkg/diff` still declares `ffi` (`0 c_sources, 0 libs`).
- `std.sig`, `pkg.sig`, and `api-diff.txt` show no additions closing the open `std.sys.Fs`,
  `std.sys.Process`, `std.sys.Net`, `std.os` (`EOPNOTSUPP`/`EMLINK`), `std.time`, `toml`, or
  `pkg/zip` gaps below (and `test_ffi`/`test_c_sources` remain absent). `docs/blood-defaults.md`
  still sets the macOS deployment target default to `15.0` (floor `14.4`), and bare item visibility
  still parses as `pub` across packages. `blood-lint.json` keeps `{"lexicon": true, "allow": []}`
  (now required to run naming rules on `pkg/`). Other compiler-behavior items below were not
  re-probed and retain their `v0.0.22`/`v0.0.23`/`v0.0.26` notes.

Resolved or improved by `v0.0.26`:
- `std.sys.IoKind.NotPermitted` splits `EPERM` from `EACCES` (`.Denied`); `format_os_error` maps
  `.NotPermitted` to `std.os.EPERM` and `is_hardlink_unsupported` now matches `.NotPermitted` (not
  `.Denied`). Raw `errno` is still omitted on named `IoKind` variants, and `EOPNOTSUPP`/`EMLINK`
  remain absent from `std.os`.
- `std.sys.Threads` (`Threads.Live` / `Threads.Denied`) is now present in `std.sig`.
- `Eq` for `()` works (`Result<(), str> == .Err(...)`); `blood guide traps` no longer recommends
  `v.reverse()` / `v.pop()`; `Option<view T>.get()?` + moved `Option` assert now passes.
- `MACOSX_DEPLOYMENT_TARGET` accepts `14.4+` (default remains `15.0`; values below `14.4` keep
  `15.0`, per `docs/blood-defaults.md`). `app/Info.plist` stays at `15.0` pending a release decision.
- `blood rewrite --pass drop-batches` removes redundant `batches:` blocks (all 10 workspace `package.blood`
  files omit `batches:`: 9 migrated during the `v0.0.26` upgrade, plus `vendor/release`; `*_tests.blood` auto-discovers into a separate test batch skipped by builds), and
  `--pass leading-dot` shortened 15 files cleanly. `docs/style.md` also removed the per-folder
  file-count cap.
- Earlier `v0.0.23` fixes kept: locked packages live in `<cache>/v1/pkgs/` (bare `blood lint` skips
  them), `bare-match-variant` pass, and unified `docs/style.md`.

Still open in `v0.0.26` (re-checked against `std.sig`, `pkg.sig`, or `blood check`):
`std.sys.Fs.sync_dir_os` without `SyncMode`, no `exchange_os`, identity-bound `remove_tree`, or path-based `chmod`,
`std.sys.Process` without `argv0` / `Stream.ClosedPipe` / `IoChild.close_stdout` /
`RawCommand.timeout_ns`, `std.sys.Net.shutdown_write` (requiring `.Net` in `spaceman.control`),
`std.time.{Duration,Instant}` still plain `{ ns }` structs, `toml.EditOp` still `Set`/`Del` only,
`pkg/diff` still declaring `ffi: Ffi { symbols: [...] }` (requiring `allow_ffi: true` and
`allow_callbacks`), `Package`/`Link` still lacking `test_ffi`/`test_c_sources`/`test_c_flags`,
`priv const EMPTY: [str] = []` and `[str; 0]` `EMPTY[0..0]` still rejected with `view_escapes`, and
a guarded sibling arm (`.Err(e) if ...`) forcing an entire `match` (including `match move`) to
borrow its scrutinee (now also rejected on tuple-destructured `while`-loop bindings; move the guard
into an `if` inside `.Err(e) => { ... }`). Not re-probed on `v0.0.26` (carried from `v0.0.23`): no `blood watch` or `pkg/ui` macOS `dlopen`
code hot-reload host (only `ui.handoff`, `Scene.resume_morph`, and async Metal shader reload), and
on Linux ext4 with a fresh `BLOOD_CACHE_DIR`, `<cache>/objs/` and
`<cache>/v1/ws/<key>/f36/k2-objects/` stored identical object blobs with zero hardlinks (4,658
shared SHA-256 blobs, 867.8 MB duplicated out of a 2.2 GB cache after full check, lint, 1,458
tests, and 2 builds) with no `v1/ws/` auto-eviction. Rows below in sections 1-4 likewise retain
their original `v0.0.22`/`v0.0.23` verification notes where not re-probed (including `pkg/ui`).

## 1. `pkg/ui` / `pkg/ui/app` / `pkg/ui/desktop` (why `spaceman.macos` skips `pkg/ui`)

| Gap | Verified location (`v0.0.22`) | Impact on Spaceman | Disposition |
| --- | --- | --- | --- |
| Fixed hotkey cap per shell | `pkg/ui/mac/shell_mac.m` (`MAX_HOTKEYS 32`), `pkg/ui/win/shell_win.c` (`MAX_HOTKEYS 16u`), Linux returns `0` | Spaceman binds up to ~90 Carbon hotkeys (10 numbered + 26 named switch/move + actions). | Own Carbon handler with a distinct signature in `spaceman.macos` (other signatures pass through); candidate for upstream `anomalyco/blood`. |
| Starts as `Regular` activation policy | `pkg/ui/mac/shell_mac.m` (`setActivationPolicy:NSApplicationActivationPolicyRegular`) | Menu-bar `LSUIElement` app may flash a Dock icon before hiding it. | Candidate for upstream `anomalyco/blood`: honor `LSUIElement` or expose an initial activation-policy option in `ui.app`. |
| Async termination & `UI_QUIT_APP` | `pkg/ui/mac/shell_mac.m`, `pkg/ui/app/spec.blood` | Returns `NSTerminateCancel` when shells exist and `NSTerminateNow` when 0 shells exist (skips parked-window restore). | Candidate for upstream `anomalyco/blood`: route `UI_QUIT_APP` to `on_quit` with 0 windows and support `NSTerminateLater` / `replyToApplicationShouldTerminate:`. |
| No incoming `application:openURLs:` | `pkg/ui/mac/shell_mac.m` (absent); `ui.desktop.open_url` is outgoing `http`/`https`/`mailto` only | Needed for `spaceman://` deep links and opening `x-apple.systempreferences:...`. | Candidate for upstream `anomalyco/blood`; keep `x-apple.systempreferences:` inside `spaceman.macos`. |
| No `NSStatusItem` / `NSStatusBar` | Absent from `pkg/ui` and `pkg/ui/desktop` | Menu bar status item with dynamic template glyph and workspace menu. | Keep in `spaceman.macos` or share a `ui.desktop` tray API. |
| Fixed `WindowLevel` enum | `pkg/ui/mac/shell_mac.m` (`Normal`, `Floating`, `Status`, `PopUp`, `ScreenSaver`) | Ghost Slots uses level `-1`; focus/drag overlays use `4`; Desk Switcher sits above status. | Candidate for upstream `anomalyco/blood`: `WindowLevel.Custom(i32)` or `BelowNormal` / `AboveStatus`. |
| Whole-window `ignores_mouse` only | `pkg/ui/mac/shell_mac.m` | HUD and native overlays need per-region hit-testing, GPU release when hidden, and explicit `CGDirectDisplayID` placement. | Candidate for upstream `anomalyco/blood`; reactive `ignores_mouse` fallback in `spaceman.macos`. |
| macOS Reduce Motion not wired | `pkg/ui/mac/shell_mac.m` | `ui.HostCap.ReduceMotion` is not reported on macOS. | Candidate for upstream `anomalyco/blood`; pass `MotionPref.Reduced` from `spaceman.macos` meanwhile. |
| `NSDraggingSource` | Absent from `pkg/ui` | Only needed by the Accessibility permission-guide drag tile. | Keep the small ARC ObjC panel inside `spaceman.macos`. |

## 2. Language, `std`, FFI, and Toolchain

| Gap | Verified location (`v0.0.22`) | Impact | Disposition |
| --- | --- | --- | --- |
| `AtomicFile.commit_durable(..., .Ordered)` still calls `F_FULLFSYNC` on parent dir | `std/sys/fs.blood` (`commit_staged` calls `Fs.sync_dir_os(dir)` without `mode`), `std/sys/fs/os.blood` (`sync_dir` calls `std.os.sync` -> `F_FULLFSYNC` on macOS) | Defeats `SyncMode.Ordered` (`F_BARRIERFSYNC`) on macOS; under heavy disk load a full drive-cache flush stalls workspace switches for seconds. Also `AtomicFile.create` masks `mode` by `umask`. | `pkg/spaceman/store/atomic.blood` uses `AtomicFile.into_parts`, `set_file_mode`, and `Fs.sync(..., .Ordered)` on both file and parent dir (zero FFI/unsafe). Candidate for upstream `anomalyco/blood`: `sync_dir_os` taking `SyncMode`. |
| Dedicated OS-thread spawn (`std.sys.Threads`) | Added by `v0.0.26` (`std.sys.Threads`, `Thread.spawn`/`Thread.join`, gated by `Cap.Scheduler`; absent in `v0.0.22`) | AX observer needs a dedicated thread with its own `CFRunLoop`; worker owns a thread-local AX handle cache; apply lanes run per-app. | Resolved upstream; `spaceman.macos` keeps `CFRunLoop` / `pthread` for now to stay `caps: []` with zero C-to-Blood callbacks. |
| `fork` cannot move non-copy/linear outer locals directly; `std.sys.Env` is non-shareable | Observed in `blood check` on `v0.0.22` | Spawned `fork` tasks cannot capture owned non-`Copy` or `linear` locals by move (such as `StateWriter` or `WorkerInit`), and cannot call `std.sys.Env` directly from background tasks. | Hand off owned/linear values through `std.sync.Channel` (or `Shared.share()` for shared state), and resolve environment paths once on the main thread into `AgentPaths` (`apps/spaceman-agent/paths.blood`). |
| `@c_fn` / `@export` constraints vs synchronous `CGEventTap` callbacks | `docs/guide/ffi.md` (`Exports: @export, @c_fn`) | `@export` / `@c_fn` require `ffi: Ffi { symbols: [...] }` (and `allow_callbacks` on consuming deps), must be non-generic, cannot declare `fails`, may only declare `needs` on non-`@indirect` `extern service`s, cannot return slices, and require `signal_safe: true` for signal handlers (plus `blood_thread_enter`/`blood_thread_leave` for foreign threads in `--emit-header`; native `staticlib`/`cdylib` entries return zero on trap). Synchronous `CGEventTap` callbacks must decide inline on the tap run loop with mutable C-side state and cannot invoke Blood runtime services or return via an async queue without re-entrant C-to-Blood callbacks. | Keep `spaceman.macos` at zero C-to-Blood callbacks. `ScrollSuppressor` (`pkg/spaceman/input/suppress.blood`) and `OptionClickContext.should_strip_option` (`pkg/spaceman/input/option_click.blood`) remain pure-Blood reference specs in `pkg/spaceman/input/`, with synchronous C counterparts in `mac/swipes.m` and `mac/input.m` kept in lockstep by `pkg/spaceman/macos/native_tests.blood`. |
| `Link.ld_flags` refuses `-F` private framework search paths | Observed in `blood build` on `v0.0.22` (`Ffi.macos: Link`) | Cannot link `/System/Library/PrivateFrameworks/SkyLight.framework` via `-F` in `pkg/spaceman/macos/package.blood`. | Load `SkyLight` and `_AXUIElementGetWindow` dynamically via `dlopen`/`dlsym` in `mac/focus.m`, `mac/command_tab.m`, `mac/input.m`, and `mac/ax.m` (also preserving graceful fallback when unavailable). |
| No test-only FFI sources, flags, or purpose defines | `compiler/drive_core/workspace/manifest/parse.blood` (`Package`/`Ffi`/`Link` field lists) and `compiler/emit/native/flags.blood` (`native_opt_flags`, verified `v0.0.23`) | `Package` lacks `test_ffi`, `Link` lacks `test_c_sources`/`test_c_flags`, and `native_opt_flags` only prepends `-O3`/`-O0` (when no explicit `-O...` flag is set) with no `-DBLOOD_TEST` or `-DNDEBUG` for `EmitPurpose.Test`/`Release`. Native parity test hooks cannot be compiled in a separate test-only `.m` target or `#ifdef`-excluded without risking `BLOOD_CC` object-cache collisions. | Isolate declarations in `pkg/spaceman/macos/mac/spaceman_mac_test.h` with `SM_TEST_HOOK` (`__attribute__((visibility("hidden")))`), bind them solely in `priv shareable extern service TestNative` inside `pkg/spaceman/macos/native_tests.blood` (auto-discovered test batch), block `spaceman_mac_test_` from `spaceman_mac.h` and non-`*_tests.blood` files in `scripts/canon-check.sh`, and assert zero `spaceman_mac_test_` symbols in release `spaceman-agent`/`spaceman` via `/usr/bin/nm` in `scripts/build-macos.sh`. |
| macOS arm64 default deployment target is `15.0` (floor `14.4`) | `docs/blood-defaults.md` (`v0.0.26`) | Default is macOS `15.0`; `MACOSX_DEPLOYMENT_TARGET` accepts `14.4+` (still above Rust's `14.0`). | `app/Info.plist` keeps `LSMinimumSystemVersion` at `15.0` (and `scripts/build-macos.sh` stamps matching `vtool` build-version metadata). |
| `std.sys.Process` lacks `argv0` override, `Stream.Fd`/`ClosedPipe`, `IoChild.close_stdout`, and `RawCommand.timeout_ns` | `std/sys.blood`, `std/sys/process.blood`, `std/sys/process/spawn.blood`, `std/sys/process/capture.blood` (`v0.0.23`; `std.sys.ProcSys` also requires `Cap.Ffi` and lacks `actions_close`) | `apps/spaceman-dev` needs `argv[0]` distinct from `executable` (for `root_help_custom_argv0` and `spaceman`), bounded closed-pipe `EPIPE` checks (pre-closed for fast CLI calls and after-first-byte for >100 KiB replay output), and a deadline on raw-byte `OsPath` launches. | Bounded `/bin/bash -c` helpers under `.Process` only (zero `Cap.Ffi`, zero `std.Unsafe`): `apps/spaceman-dev/cli.blood` uses `exec -a` for `argv0`, and shared `apps/spaceman-dev/harness.blood` provides `run_epipe_timed` (`std.sys.spawn_io` with `own_group: true`, `reset_sigpipe: true`, `timeout_ns`, and `IoChild.wait` for both `cli.blood` and `replay.blood`) and `run_raw_arg_timed` (POSIX `%b` octal encoding decoded via `printf -v '%b'` + `exec` under `std.sys.run_bytes`). Candidate for upstream `anomalyco/blood`. |
| `std.sys.Fs` lacks `exchange_os` (raw `OsPath` atomic exchange) | `std/sys/fs.blood:307` (`v0.0.26`: `Fs.exchange` exists and calls `renameatx_np(RENAME_SWAP)` on macOS, taking `str` only; `exchange_os` is absent) | Atomic directory/entry exchange cannot address non-UTF-8 POSIX paths without lossy decoding, which would risk aliasing a `U+FFFD` sibling path. | `spaceman-dev exchange` reads `std.os.args_bytes()` and strictly rejects invalid UTF-8 to avoid `U+FFFD` aliasing. Candidate for upstream `anomalyco/blood`: `exchange_os`. |
| `std.sys.Fs` lacks identity-bound `remove_tree` / `DirFd` without `.Ffi` | `std/sys/fs.blood:185`, `std/sys/fs/tree.blood:588-607`, `std/os/fd/dir.blood:47-199` (`v0.0.26`) | `remove_all_tracking` opens `target` via `DirFd.open_dir_nofollow` (after a fast-path `rmdir`) without checking `fstat` against an expected `FileId`, and `std.os.DirFd` requires `std.os.Libc` (`.Ffi`). Zero-FFI `vendor/release` `discard` and `remove_owned` therefore check `Fs.stat` (`lstat`) and call `Fs.remove_tree` as separate pathname steps. | Keep `vendor/release` zero-FFI (do not add `ffi:`/`Libc`), stage fetch scratch inside mode-`0700` `updates/` and bundle siblings in the app's parent dir, document the non-atomic check/delete boundary in `stage.blood`/`fetch.blood`, with `remove_tree_matching(path, FileId)` as a candidate for upstream `anomalyco/blood`. |
| `std.sys.Unix` requires `Cap.Net`, no `Unix.shutdown_write` or socket timeouts | `std.sig` (`std.sys.Unix`, `std.sys.Net`) | Local-only `control.sock` must declare `.Net` and call `std.sys.Net.shutdown_write`; timeouts use `std.sys.Poll`. (`Unix.listen_with_mode` and `Unix.peer` work cleanly.) | Isolate `.Net` strictly in `spaceman.control` (and the two apps consuming it); candidate for upstream `anomalyco/blood`. |
| `std.json` derive omits `skip`, `untagged`, `BTreeMap`/`BTreeSet` | `std.sig` (`std.json.Attrs`) | Needed for `ObservedWindow` privacy, `WorkspaceId` (`1` or `"A"`), `BindingState.Bound` flattening, and sorted `[[k, v]]` maps. | Explicit `std.json.Writer`/`Cursor` codecs in `pkg/spaceman/json.blood`. |
| No `dup2` / path `chmod` in `std.sys.Fs` | `std/sys/fs.blood` (`v0.0.23`: `std.sys.set_file_mode(fd, mode)` calls `fchmod` with `FILE_MODE_MASK = 4095u32` / `0o7777`; no path-based `chmod(2)`) | `agent.log` redirects stderr via `dup2`. For permission tightening, `set_path_mode` in `pkg/spaceman/store/paths.blood` must open a descriptor first: it opens `.Read` and falls back to `.WriteOnly` (non-creating, non-truncating; `.Append` includes `O_CREAT`) on `.Denied`, which handles owner-write-only files such as `0o222`, but cannot tighten owner-unreadable-and-unwritable files (such as `0o066`) or owner-unreadable directories (for example under a `umask` stripping `0o400`) where `chmod(2)` would succeed for the owner. | `Host.redirect_stderr` performs `dup2` in `spaceman.macos`; `agent_log.blood` and `journal.blood` tighten their already-open `fd` before/during rotation; keep `set_path_mode` pure `std.sys.Fs` with `.Read` -> `.WriteOnly` fallback with path-based `chmod` (`set_path_mode`) as a candidate for upstream `anomalyco/blood`. |
| `std.sys.IoError` omits raw `errno` on named `IoKind` variants and `Show` prepends `path:` | `std/sys.blood` (`std.sys.IoError`, `std.sys.IoKind`, `io_kind`, `impl std.Show for std.sys.IoError`) | `IoError` stores only `{ kind, path }`; `io_kind` splits `EPERM` (`.NotPermitted`) from `EACCES` (`.Denied`) as of `v0.0.24`, and keeps the raw code only on `.Other { code }`. `Show` prepends `path: ` when non-empty and omits `(os error N)`, doubling paths in `"failed to read $path: $error"` and diverging from Rust's `std::io::Error` `Display`. | Handled by `spaceman.store.format_os_error` in `pkg/spaceman/store/paths.blood` using target-specific `std.os.E*` constants and `std.os.Errno.message` (with `.Other { code }` preserved verbatim, `.Denied` mapped to `EACCES`, and `.NotPermitted` mapped to `EPERM`). Candidate for upstream `anomalyco/blood`: raw `errno` preservation. |
| `std.time.Duration` / `Instant` lack methods prior to sealing | `std.sig` (`std.time`) | `Duration.ns` and `Instant.ns` are still the only way to compare/convert in `v0.0.22` (slated to be sealed with `to_nanos()`/`Duration.*`). | Isolate `Instant.ns` / `Duration.ns` reads to `pkg/spaceman/time.blood` (and `Timestamp.ns` in `store/paths.blood`). |
| `std.text.trim` is ASCII-only | `std.sig` | `DeepLink.parse_input`, `window/memory.blood`, `control`, and `config` match Rust's Unicode `str::trim` / `trim_end`. | Shared `spaceman.trimmed_unicode` and `spaceman.trimmed_unicode_end` in `pkg/spaceman/text.blood`. |
| `std.text.lower` omits Unicode SpecialCasing and case properties | `std.sig` (`std.text.lower`, `std.text.lower_char`, `std/unicode.blood`) | Performs simple 1-to-1 UnicodeData mapping without unconditional `U+0130` (`İ` -> `i\u{0307}`) or contextual Greek final sigma `U+03A3` -> `ς`, and exposes no `is_case_ignorable`, `is_cased`, or `general_category`. | Handled by `spaceman.lowercased_unicode` in `pkg/spaceman/text.blood`, embedding the compact UCD 16.0.0 `Case_Ignorable` and `Cased` delta-varint tables from `anomalyco/blood`'s `pkg/regex/ucd/unicode16_props.blood`. |
| `std.json.Cursor.depth` is `priv` and `MAX_DEPTH` is 128 inclusive | `std/json.blood` | `serde_json` starts at `remaining_depth = 128`, decrements before entering a container, and fails at 0 (max 127 nested containers). External callers of `LayoutTree.from_json_cursor` cannot read the enclosing `Cursor` depth automatically. | `pkg/spaceman/layout/json.blood` enforces `< 128` (max 127) and `WorkspaceState.decode_layouts` passes `outer_depth = 2` for top-level `layouts` and `4` for `display_pools[].layouts` via `layout_decode_tree_json`; other embedded callers of `LayoutTree.from_json_cursor` rely on `std.json.MAX_DEPTH` (128). |
| `std.text.upper` omits Unicode SpecialCasing | `std.sig` (`std.text.upper`, `std.text.upper_char`) | Performs simple 1-to-1 mapping without multi-scalar SpecialCasing expansions (such as `ß` `U+00DF` -> `SS`, ligatures, and `և` -> `ԵՒ`), diverging from Rust `str::to_uppercase`. | Handled by `spaceman.uppercased_unicode` in `pkg/spaceman/text.blood`. |
| `priv` dotted companions are strictly file-local | Observed in `blood check` on `v0.0.22` | `priv fn Type.helper`, `priv layer Backend.Memory`, and `priv service Backend.TestControl` are visible only in their defining file, whereas plain `priv fn` is package-wide. Multi-file test suites in the same package cannot share a `priv` dotted test layer or control service. | Mark shared test layers and control services in `*_tests.blood` (such as `Backend.Memory` / `Backend.TestControl` and `LoopHost.Memory` / `LoopHost.TestControl`) `pub` inside the `.Test` batch, and use plain `priv fn` for cross-file package-internal helpers. |
| `priv const EMPTY: [str] = []` / `EMPTY[0..0]` rejected with `view_escapes` | Observed in `blood check` on `v0.0.22` | Returning an empty slice view from a module-level constant fails borrow checking with `view_escapes` even though the slice has zero elements. | Workaround: slice an existing borrowed slice of the same element type (for example `config.launch_bundles[0..0]`). |
| Callback parameter types cannot declare `needs { S }` | Observed in `blood check` on `v0.0.22` | Function-typed parameters (`A -> B`) cannot carry a `needs { S }` capability set, preventing higher-order helpers from accepting effectful callbacks directly. | Structure effectful callers (such as `SecureInputWatch`) as two-step check/apply calls or pass precomputed maps. |
| `Option<view T>.get()?` + moved `Option` assert fails lowering | Fixed by `v0.0.26` (was `v0.0.22`) | Re-probed on `v0.0.26` with `first_item(...) -> Option<view Item>` and `assert v.field == .Some(move x)`: passes. | Resolved. |
| No tuple-literal field defaults, no plain `type` alias (`Eq` for `()` fixed by `v0.0.26`) | `Eq` for `()` verified on `v0.0.26`; rest `v0.0.22` | `Result<(), E> == .Err(...)` now works; `type` is only for `where` refinements (no alias for `WindowMinimums`). | Minor ergonomics; keep `point` required and spell out `std.BTreeMap<PhysicalWindowId, (i32, i32)>`. |
| Bare `blood lint` lints `.blood/pkgs/*` | Fixed in `v0.0.23` (was `v0.0.22`) | Locked packages now live in `<cache>/v1/pkgs/`; bare `blood lint` reports 0 findings. | Resolved; `scripts/check.sh` continues passing `pkg apps`. |
| `blood lint --json` emits `span: null` on `large_copy_struct`, `unmarked_copy`, and `assertless_test` | Observed in `blood lint --json` on `v0.0.22` | These diagnostics lack a file/line span and must be located by `symbol` / `def` instead of `span.file`. | Locate by symbol name when triaging; candidate for upstream `anomalyco/blood`. |
| `blood test` refuses selections over 500 reaching tests without `--all-reaching` | Observed in `blood test` on `v0.0.22` | Full-workspace `blood test` exits with a refusal once the reaching test count exceeds 500. | Pass `blood test --all-reaching` in `scripts/check.sh` (and keep narrow filters during targeted runs). |
| `blood guide traps` contradicts `reverse_pop_drain` | Fixed by `v0.0.26` (was `v0.0.22`/`v0.0.23`) | `blood guide traps` no longer mentions `reverse` or `pop`. | Resolved. |

## 3. `pkg/toml`, TLS, and Updater

- **`pkg/toml` CST editing:** `toml.EditOp` has `Set` and `Del` only: no indexed `Insert` (for
  `rules add --position N` or inline-array entries), no detached-comment-preserving `Del`, and no
  empty-table pruning, and `insert_new_table_section` only places new subtables beside their owner
  for array-of-tables parents (plain `[parent]` subtables like `[settings.gaps]` append at EOF).
  `pkg/spaceman/config/{comments,edit}.blood` and `edit/toml.blood` bridge these cleanly over
  `toml.parse_cst_bytes_with` and re-validates with `toml.check_with`. Also note `pkg/toml` has no
  inline-table-to-standard-table promotion op: `toml.edit_with` edits non-empty inline tables
  (`bindings = { ... }`, root `shortcuts = { ... }`) in place while preserving valid TOML and
  detached-comment section order, whereas oracle `agent/src/rules/shortcuts.rs::promote_table_at`
  promotes them to `[shortcuts.bindings]` / `[shortcuts]` (verified in `edit_parity_tests.blood`,
  recorded in `docs/plan.md` section 7). Candidate for upstream `anomalyco/blood`.
- **`pkg/toml` `toml.Value` lacks key/value source spans:** `toml.Value` carries no key or value
  spans, and `pkg/toml` parse diagnostics report a single-line line/column message rather than the
  Rust `toml` crate's multi-line caret/snippet block. This accounts for the 3 explicit `pkg/toml`
  `CLI_ALLOWED_NON_EXACT` cases in `apps/spaceman-dev/cli/compare.blood` (`config_check_sub_invalid`,
  `config_check_invalid_toml`, and `config_check_unknown_field`, where the exact serde
  unknown-field message line is still asserted via `stderr_contains`).
- **`pkg/zip` lacks raw extra-field blocks and local record boundaries (`v0.0.26`):** `pkg/zip`'s
  public entry projection (`pkg/zip/zip.blood`, `pkg/zip/zip/directory.blood`) drops raw local and
  central extra-field blocks and local record offsets/boundaries required by Release v1's strict
  pre-`ditto` ZIP32 audit (rejecting unknown extras, local/central drift, and escaping links).
  `vendor/release/src/zip.blood` retains its standalone auditor until `pkg/zip` exposes a bounded
  record-audit interface upstream.
- **Unaudited `pkg/tls` / `pkg/http/tls` / `std.crypto`:** marked early pre-alpha and unaudited, with
  no `NSURLSession` binding. The vendored `vendor/release` auto-updater therefore uses system TLS
  roots via `/usr/bin/curl --proto =https` (zero `.Net` cap, zero FFI) instead of `pkg/tls`.
- **Transitive `Dep.caps` grant for pure-only `vendor/release` callers (`v0.0.26`):** `package.blood`
  requires a consumer to grant all of a dependency's declared `caps` even when calling only pure
  functions, and to declare those caps on the consumer itself. `apps/spaceman-cli/package.blood` and
  `apps/spaceman-dev/package.blood` call only pure `release.is_version`, yet must grant
  `caps: [.Clock, .Fs, .Process, .Random]` on `Dep { name: "release", ... }` and therefore include
  `.Random` in their own `caps` (neither app binds `std.sys.Random.Live` or uses randomness).
  Candidate for upstream `anomalyco/blood`: call-graph-scoped capability grants on `Dep` (or
  splitting pure version helpers out of `vendor/release`).

## 4. macOS Framework Bindings Absent from `anomalyco/blood`

Kept inside the single thin `pkg/spaceman/macos` package using ARC `.m` files for C/CF/AX/CG/AppKit
glue (zero `pkg/ui`, zero `pkg/objc`, zero `std.Unsafe`): `AXUIElement`/`AXObserver`,
`CGWindowList`/`CGEventTap`/`CGDisplay`/`CGWarpMouseCursorPosition`, Carbon
`TIS*`/`UCKeyTranslate`/`IsSecureEventInputEnabled`, IOKit `IORegistry`, `SMAppService`,
`NSWorkspace` notifications and icon rasterization, `NSRunningApplication`, `NSScreen`,
`NSEvent`/`NSTouch`, `NSUserDefaults`, `NSSound`, `proc_pidinfo`/`proc_pidpath`, and the narrow
dynamic SkyLight symbols.
