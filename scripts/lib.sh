#!/usr/bin/env bash
# Shared toolchain-version and Blood compiler discovery helpers for scripts/.
# Sourced by scripts/check.sh and scripts/build-macos.sh; assigns variables
# directly instead of printing through command substitution so callers keep
# `set -e` active on macOS Bash 3.2.
# shellcheck disable=SC2034

# Sets `SPACEMAN_BLOOD_VERSION` from `<root>/workspace.blood` (empty if absent).
spaceman_read_toolchain_version() {
    local repo_root="$1"
    SPACEMAN_BLOOD_VERSION="$(sed -n 's/^[[:space:]]*toolchain:[[:space:]]*"\([^"]*\)".*/\1/p' "$repo_root/workspace.blood" 2>/dev/null | head -n 1 || true)"
}

# Resolves the pinned Blood compiler for `<root>` into `SPACEMAN_BLOOD_BIN`,
# exiting 1 with a diagnostic if unavailable.
spaceman_find_blood() {
    local repo_root="$1"
    local caller="$2"
    if [ -z "${SPACEMAN_BLOOD_VERSION:-}" ]; then
        echo "$caller: could not read toolchain version from workspace.blood." >&2
        exit 1
    fi
    if [ -n "${BLOOD_BIN:-}" ]; then
        if [ -f "$BLOOD_BIN" ] && [ -x "$BLOOD_BIN" ]; then
            SPACEMAN_BLOOD_BIN="$BLOOD_BIN"
            return 0
        fi
        echo "BLOOD_BIN is not an executable file: $BLOOD_BIN" >&2
        exit 1
    fi
    local candidate
    for candidate in \
        "$repo_root/.toolchain/blood-${SPACEMAN_BLOOD_VERSION}/blood" \
        "$HOME/.local/opt/blood-${SPACEMAN_BLOOD_VERSION}/blood" \
        "$HOME/.blood/toolchains/v${SPACEMAN_BLOOD_VERSION}/blood"
    do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            SPACEMAN_BLOOD_BIN="$candidate"
            return 0
        fi
    done
    candidate="$(command -v blood 2>/dev/null || true)"
    if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
        local got
        got="$("$candidate" --version 2>/dev/null || true)"
        case "$got" in
            "blood ${SPACEMAN_BLOOD_VERSION} "*|"blood ${SPACEMAN_BLOOD_VERSION}")
                SPACEMAN_BLOOD_BIN="$candidate"
                return 0
                ;;
        esac
    fi
    echo "Blood v${SPACEMAN_BLOOD_VERSION} not found; run scripts/install-toolchain.sh or set BLOOD_BIN." >&2
    exit 1
}
