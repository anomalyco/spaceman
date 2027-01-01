#!/usr/bin/env bash
# Thin wrapper around the pure-Blood `spaceman-dev canon` static gate.
# Watches vendor/release as well because spaceman-dev links it for `check-version`.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${SPACEMAN_DEV_BIN:-}" ]; then
    bin="$SPACEMAN_DEV_BIN"
elif [ ! -e "$root/out/spaceman-dev" ] && [ ! -L "$root/out/spaceman-dev" ] \
    && [ -f "$root/.build/spaceman-dev" ] && [ -x "$root/.build/spaceman-dev" ]; then
    bin="$root/.build/spaceman-dev"
else
    bin="$root/out/spaceman-dev"
fi

if [ ! -f "$bin" ] || [ ! -x "$bin" ] \
    || [ "$root/package.lock" -nt "$bin" ] \
    || [ -n "$(find "$root/apps/spaceman-dev" -type f -newer "$bin" -print -quit 2>/dev/null)" ] \
    || [ -n "$(find "$root/vendor/release" -type f -newer "$bin" -print -quit 2>/dev/null)" ]; then
    echo "canon-check: $bin is missing or stale; run scripts/build-macos.sh --tools (builds out/spaceman-dev on macOS) or scripts/check.sh canon (builds .build/spaceman-dev)." >&2
    exit 1
fi

exec "$bin" canon "$root"
