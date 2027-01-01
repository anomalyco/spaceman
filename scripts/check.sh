#!/usr/bin/env bash
# Portable workspace check, canon, lint, test, build, and differential parity runner.
#
# Usage:
#   scripts/check.sh [all | check | canon | lint | test | build | parity] [extra `blood test` args...]
#
# Environment:
#   BLOOD_BIN                 Override path to the Blood compiler matching workspace.blood.
#   BLOOD_CC                  Optional C compiler override (on Linux, auto-picks clang-19/18/clang).
#   SPACEMAN_ORACLE           Path to a Rust oracle `spaceman` binary (required for `all` and `parity`).
#   SPACEMAN_ALLOW_NO_ORACLE  Set to 1 to explicitly skip parity when SPACEMAN_ORACLE is unavailable.
#   SPACEMAN_CANON_PRIVATE_PATTERNS
#                             Optional path to a local file of extra ASCII regex patterns (one per
#                             line; blank lines and `#` comments ignored) checked by `canon`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
mode="${1:-all}"
shift || true

case "$mode" in
    -h|--help)
        cat <<'EOF'
Usage: scripts/check.sh [all | check | canon | lint | test | build | parity] [args...]

Modes:
  all     Run check, canon, lint (0 findings), test --all-reaching, build, CLI smoke,
          and differential parity against SPACEMAN_ORACLE (set SPACEMAN_ALLOW_NO_ORACLE=1
          to skip parity explicitly).
  check   Run `blood check`.
  canon   Build .build/spaceman-dev and run `spaceman-dev canon .`.
  lint    Run canon and `blood lint --json pkg apps` filtered by `spaceman-dev lint-filter`.
  test    Run `blood test` with any trailing arguments (defaults to `--all-reaching`).
  build   Build .build/spaceman and .build/spaceman-agent and run CLI smoke checks.
  parity  Build .build/spaceman-dev and .build/spaceman and run parity against SPACEMAN_ORACLE.
EOF
        exit 0
        ;;
    all|check|canon|lint|test|build|parity)
        ;;
    *)
        echo "unknown mode: $mode (expected all|check|canon|lint|test|build|parity)" >&2
        exit 2
        ;;
esac

if [ -n "${BLOOD_CC:-}" ]; then
    case "$BLOOD_CC" in
        */*) ;;
        *)
            resolved_cc="$(command -v "$BLOOD_CC" 2>/dev/null || true)"
            if [ -n "$resolved_cc" ]; then
                BLOOD_CC="$resolved_cc"
                export BLOOD_CC
            fi
            ;;
    esac
elif [ "$(uname -s)" = "Linux" ]; then
    for cc in clang-19 clang-18 clang; do
        if command -v "$cc" >/dev/null 2>&1; then
            BLOOD_CC="$(command -v "$cc")"
            export BLOOD_CC
            break
        fi
    done
fi

if [ -n "${SPACEMAN_ORACLE:-}" ]; then
    case "$SPACEMAN_ORACLE" in
        /*) ;;
        *)
            oracle_dir="$(dirname -- "$SPACEMAN_ORACLE")"
            if [ -d "$oracle_dir" ] && resolved_dir="$(CDPATH='' cd -- "$oracle_dir" 2>/dev/null && pwd)"; then
                SPACEMAN_ORACLE="${resolved_dir%/}/$(basename -- "$SPACEMAN_ORACLE")"
            else
                SPACEMAN_ORACLE="${PWD%/}/$SPACEMAN_ORACLE"
            fi
            export SPACEMAN_ORACLE
            ;;
    esac
fi

# shellcheck source=scripts/lib.sh
. "$root/scripts/lib.sh"
spaceman_bootstrap_blood "$root" "check.sh"
blood="$SPACEMAN_BLOOD_BIN"

lint_tmp_file=""
cleanup_check_tmp() {
    if [ -n "$lint_tmp_file" ]; then
        rm -f "$lint_tmp_file"
        lint_tmp_file=""
    fi
}
trap cleanup_check_tmp EXIT
trap 'cleanup_check_tmp; exit 129' HUP
trap 'cleanup_check_tmp; exit 130' INT
trap 'cleanup_check_tmp; exit 143' TERM

build_dev_tool() {
    mkdir -p .build
    "$blood" build spaceman_dev.main -o .build/spaceman-dev
}

run_lint() {
    local lint_rc=0
    lint_tmp_file="$(mktemp)"
    "$blood" lint --json pkg apps >"$lint_tmp_file" || lint_rc=$?
    .build/spaceman-dev lint-filter "$lint_tmp_file" || { cleanup_check_tmp; return 1; }
    cleanup_check_tmp
    if [ "$lint_rc" -ne 0 ]; then
        return "$lint_rc"
    fi
}

run_cli_smoke() {
    local expected_sha="3a92386dc5cea4c2c0e33989c5d18cf0ec69df3a54332095d487ddf75d22bf06"
    local actual_sha
    .build/spaceman config-check config.example.toml >/dev/null
    if command -v sha256sum >/dev/null 2>&1; then
        actual_sha="$(.build/spaceman replay fixtures/ghostty-tab-replacement.json | sha256sum | awk '{print $1}')"
    else
        actual_sha="$(.build/spaceman replay fixtures/ghostty-tab-replacement.json | shasum -a 256 | awk '{print $1}')"
    fi
    if [ "$actual_sha" != "$expected_sha" ]; then
        echo "replay smoke mismatch: got $actual_sha, expected $expected_sha" >&2
        exit 1
    fi
    echo "cli-smoke: ok (config.example.toml + ghostty-tab-replacement.json)"
}

run_parity() {
    local oracle="${SPACEMAN_ORACLE:-}"
    local allow_missing="${SPACEMAN_ALLOW_NO_ORACLE:-0}"
    if [ -z "$oracle" ]; then
        if [ "$allow_missing" = "1" ]; then
            echo "parity: skipped (SPACEMAN_ALLOW_NO_ORACLE=1)"
            return 0
        fi
        echo "ERROR: set SPACEMAN_ORACLE to a Rust oracle spaceman binary (or SPACEMAN_ALLOW_NO_ORACLE=1 to skip)." >&2
        exit 1
    fi
    if [ ! -f "$oracle" ] || [ ! -x "$oracle" ]; then
        if [ "$allow_missing" = "1" ]; then
            echo "parity: skipped (oracle binary missing: $oracle; SPACEMAN_ALLOW_NO_ORACLE=1)"
            return 0
        fi
        echo "ERROR: oracle binary missing or not executable: $oracle (set SPACEMAN_ALLOW_NO_ORACLE=1 to skip)." >&2
        exit 1
    fi
    .build/spaceman-dev parity-replay "$oracle" .build/spaceman
    .build/spaceman-dev parity-cli "$oracle" .build/spaceman
}

case "$mode" in
    check)
        "$blood" check
        ;;
    canon)
        build_dev_tool
        .build/spaceman-dev canon .
        ;;
    lint)
        build_dev_tool
        .build/spaceman-dev canon .
        run_lint
        ;;
    test)
        if [ "$#" -gt 0 ]; then
            "$blood" test "$@"
        else
            "$blood" test --all-reaching
        fi
        ;;
    build)
        mkdir -p .build
        "$blood" build spaceman_cli.main -o .build/spaceman
        "$blood" build spaceman_agent.main -o .build/spaceman-agent
        run_cli_smoke
        ;;
    parity)
        build_dev_tool
        "$blood" build spaceman_cli.main -o .build/spaceman
        run_parity
        ;;
    all)
        "$blood" check
        build_dev_tool
        .build/spaceman-dev canon .
        run_lint
        "$blood" test --all-reaching
        "$blood" build spaceman_cli.main -o .build/spaceman
        "$blood" build spaceman_agent.main -o .build/spaceman-agent
        run_cli_smoke
        run_parity
        ;;
    *)
        echo "unknown mode: $mode (expected all|check|canon|lint|test|build|parity)" >&2
        exit 2
        ;;
esac
