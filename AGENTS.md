# Blood Spaceman Contributor Guide

Clean-sheet rewrite of Spaceman in idiomatic Blood `v0.0.27`, living on the `blood` branch of
`anomalyco/spaceman`. The Rust version lives on `dev`. Open pull requests against `blood`; changes
under `.github/` require `@thdxr` review (see `.github/CODEOWNERS`).

## Frozen Oracle

- Repo: `anomalyco/spaceman`, commit `611e25195089729622d9d8c1c4d9174803f498a3`
  (`v0.3.11-40-g611e2519`, version `0.3.11`), plus intentionally ported upstream fixes through
  `#1042` (`0b2df7cf`; see `docs/plan.md` section 7).
- Treat the Rust oracle as strictly read-only. Never weaken an oracle expectation to pass.
- See `docs/plan.md` for the feature/LOC/API inventory and phased milestones, `docs/interface.md`
  for package and capability boundaries, and `docs/blood-gaps.md` for verified `anomalyco/blood`
  `v0.0.27` gaps.

## Blood Canon (`v0.0.27`)

Follow `anomalyco/blood`'s `docs/style.md`, `docs/invariants.md`, and `docs/blood-defaults.md` (zero shims, zero
`@deprecated`, one canonical name per concept). `blood-lint.json` enables
`{"lexicon": true, "allow": []}`; the gate is `0` findings (warnings and advice) plus
`scripts/canon-check.sh`.

- **Visibility:** explicit `pub` or `priv` on every top-level item and every struct field (bare
  still parses as `pub` in `v0.0.27`). Cross-package `priv` field reads are refused.
- **Surface syntax:** leading-dot enum variants, bare match variants when ignoring all fields (omit `{ .. }`),
  brace closures (no `|x|`), arrow types (`A -> B`),
  `for ... else`, `xs.len()` (never field `.len`), `key: value` attributes, no `let mut`, no
  trailing `;` (including `namespace`), no `from {}`, no `Option.Some { value: }`, no `Map.lookup`,
  no `Vec.*_linear`, and no `const X: Vec<T>` / `buf<T>` (use `[T]` or `[T; N]`). In struct/variant patterns, `{ CONST }` binds a local; write `{ CONST: CONST }` to match a const or unit variant.
- **Full words by default:** spell out `Options`, `Config`, `Context`, `Document`, `Command`,
  `Buffer`, `Error`, `capacity()`, `width`, `height`, `padding` (keep ubiquitous `id`, `len`, `fd`,
  `url`, `--json`). Never add `*Opts`, `*Cfg`, `*Ctx`, `*Ctrl`, `*Doc`, `*Cmd`, `*Buf`, `*Err`,
  `*ErrorKind`, `*Fault`, `Safe*`, or `*Service`.
- **Companions, errors, and layers:** use dotted `Owner.Companion` (`Engine.SpaceSnapshot`,
  `Anomaly.Kind`, `WorkspaceState.Slot`, `WindowMru.Entry`, `Swipe.Threshold`; avoid dotted
  `type`/`trait`/`bundle` inside a `namespace` in `v0.0.27`). Package contract
  errors are bare `Error`; type-owned errors are `Owner.Error`; ownerless secondary errors are
  `FooError`. Flat `enum Error` when variants share no metadata; otherwise `struct Error` starting
  with `kind: Error.Kind` plus applicable `at`, `line`, `column`, `message` in order. Name service
  layers `Service.Impl` (`.Live`, `.Memory`, `.None`, `.TestControl`, `.Fixed`).
- **Verbs, ownership, and order:** `as_*` borrows only (no `to_*` twin); `to_*` copies/allocates
  (use `to_str`, never copying `as_str`); `into_*` consumes `move`; `from_*` constructs (no `of_*`
  or `make_*`). Imperatives mutate in place, participles return values (`trimmed_unicode`). Bare
  noun getters; `is_*`/`has_*`/`contains` predicates; no `*_opt`, `*_view`, `*_cloned`, `*_owned`,
  `*_fast`, `*_checked`, or `io_*`. Reserve `try_*` strictly for immediate non-blocking,
  non-growing calls, and `add` for arithmetic. Put `mut out` first on appenders/mutators and last
  on `*_into`/`drain`. Use `_at` consistently for explicit-path `spaceman.store` variants.
- **Types and flags:** `@derive(Copy)` on all-`Copy` types `<= 64` bytes (never `> 64` bytes). Zero
  `bool` parameters in non-test functions (and zero trailing in tests) (use `@derive(Copy)` enums or defaulted records). Prefer `std.BTreeMap`
  and `std.BTreeSet` for deterministic ordering.
- **Packages, folders, and files:** child `package.blood` only at real capability, FFI, or
  optional-dependency boundaries. Internal splits are plain subfolders sharing the parent
  `namespace` (never child submodule namespaces until compiler parent-private access lands, and no
  `*.engine` namespaces). Put facade `foo.blood` beside `foo/` (no subfolder stutter
  `foo/foo.blood`), fold 3+ `x_*` files into `x/`, avoid catch-alls (`util/`, `misc/`, `helpers/`,
  `common/`), and split files for mixed concepts or merge hotspots (no file-count limit per folder). No 2-4 letter
  file-scope prefixes; prefer `priv fn Type.helper` (file-local) or descriptive English names.
  Plural `*_tests.blood` beside source; omit redundant `batches:` in `package.blood` (auto-discovered test batch). Apps use `kebab-case` with
  `main.blood` (note: `spaceman-cli` preserves exact oracle CLI grammar/help text, `--json`, and
  clean `EPIPE` via `ignore_sigpipe` + `write_out_or_broken_pipe`).
- **FFI, vendored code, and typography:** zero `std.Unsafe` or `extern service` outside
  `pkg/spaceman/macos/`. `vendor/release` keeps its upstream API signatures (excluded from
  `blood lint --json pkg apps`) while passing `spaceman-dev canon`'s zero-FFI, zero-unsafe,
  zero-Python, privacy, and typography checks. Zero em dashes or en dashes in authored files (use
  `\u{2013}` / `\u{2014}` for oracle string parity; `fixtures/` holds verbatim oracle copies). Keep
  `AGENTS.md` at or under 8 KiB with no line-number citations.

## Product, Recovery, and Privacy Invariants

- Logical slot identity (`SlotId`) is durable; physical `PhysicalWindowId` bindings are replaceable
  evidence. Incomplete/unavailable observations never prove absence.
- Persist `parked-windows.json` before moving any window off-screen; remove an entry only after
  restoration succeeds and removal is durably persisted.
- `ObservedWindow.title` and `ObservedWindow.document` stay in memory solely for local rule
  matching and mode-`0600` `window-memory.json`. They must never enter `std.Show`, logs, `doctor`,
  HUD/switcher/overlay UI, fixtures, snapshots, or control responses.
- Keep `control.sock` and `control.lock` at mode `0600` under Application Support with bounded
  4 KiB newline-framed requests.
- `SpacemanDev.app` (`anomaly.spaceman.blood-dev`, including both `spaceman-agent` and
  `Contents/MacOS/spaceman`) defaults to `Spaceman-blood-dev` and refuses
  `SPACEMAN_APPLICATION_SUPPORT` pointing at or inside the live `Spaceman` directory (exit `2`) so
  `anomaly.spaceman` state is never disturbed.
- Keep personal paths, usernames, hostnames, and private machine data out of commits and fixtures.

## Verification

- Install the pinned, SHA-256-verified Blood `v0.0.27` toolchain into `.toolchain/blood-0.0.27/`
  with `scripts/install-toolchain.sh`.
- Run workspace checks, canon, lint (`0` findings), tests, builds, and CLI smoke via
  `scripts/check.sh [all | check | canon | lint | test | build | parity]` (`all` and `parity`
  require `SPACEMAN_ORACLE` pointing to a Rust oracle `spaceman` binary, or explicit
  `SPACEMAN_ALLOW_NO_ORACLE=1` to skip).
- On macOS (Apple silicon), build and test with `scripts/build-macos.sh` (`--dev`, `--release`,
  `--tools`, `--test`, `--previews`, `--sign-only`). Never run live window-moving harnesses on an
  active desktop session.
- Run `scripts/canon-check.sh` for fast static checks against an existing `out/spaceman-dev`
  (rebuild with `scripts/build-macos.sh --tools` or run `scripts/check.sh canon` when missing or
  stale).
- Validate release metadata and bundles with `scripts/validate-release.sh` (`--metadata-only`,
  `--unsigned <bundle>`, or `<bundle> <zip>`).
