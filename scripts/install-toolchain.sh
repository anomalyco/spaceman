#!/usr/bin/env bash
# Download, SHA-256-verify, and unpack the pinned Blood compiler (matching workspace.blood)
# into .toolchain/blood-<version>/ (or BLOOD_INSTALL_DIR). No GitHub token required.
#
# Usage:
#   scripts/install-toolchain.sh [--force] [--tarball FILE] [--print-bin]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
blood_ver="0.0.27"
blood_tag="v${blood_ver}"
blood_repo="anomalyco/blood"
owner_name=".spaceman-blood-toolchain"
owner_value="anomalyco/spaceman install-toolchain.sh"

# shellcheck source=scripts/lib.sh
. "$root/scripts/lib.sh"
spaceman_read_toolchain_version "$root"
if [ "$SPACEMAN_BLOOD_VERSION" != "$blood_ver" ]; then
    printf 'install-toolchain.sh: workspace.blood pins toolchain "%s", expected "%s".\n' "$SPACEMAN_BLOOD_VERSION" "$blood_ver" >&2
    exit 1
fi

dest="${BLOOD_INSTALL_DIR:-$root/.toolchain/blood-${blood_ver}}"
while [ "${#dest}" -gt 1 ] && [ "${dest%/}" != "$dest" ]; do
    dest="${dest%/}"
done
stamp="$dest/.sha256"
owner_marker="$dest/$owner_name"
force=0
local_tarball=""
print_bin=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --force) force=1; shift ;;
        --print-bin) print_bin=1; shift ;;
        --tarball)
            [ -n "${2:-}" ] || { echo "install-toolchain.sh: --tarball requires a file" >&2; exit 2; }
            local_tarball="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/install-toolchain.sh [--force] [--tarball FILE] [--print-bin]

Downloads and SHA-256-verifies the pinned Blood compiler and bundled std-store
from https://github.com/anomalyco/blood/releases into .toolchain/blood-<version>/
(override with BLOOD_INSTALL_DIR). Refuses to overwrite a symlink, regular file,
or non-empty directory that was not created by this script.
EOF
            exit 0
            ;;
        *)
            printf 'install-toolchain.sh: unknown option: %s\n' "$1" >&2
            exit 2
            ;;
    esac
done

host_os="$(uname -s)"
host_arch="$(uname -m)"
case "${host_os}/${host_arch}" in
    Darwin/arm64)
        platform="macos-arm64"
        expected_sha256="cc95dee3f8a31e936fe7514a99278d6b0498cbb72079a117b37cb08515e1ce2a"
        ;;
    Linux/x86_64)
        platform="linux-x86_64"
        expected_sha256="cf8ed8424b7a6bf28425c3464ba9f4d4c005bd0a3c424a14df612ece0e28878a"
        ;;
    Linux/aarch64|Linux/arm64)
        platform="linux-arm64"
        expected_sha256="ad4bcbe4fe12e65ca046b0d20f3ee0da6071c7149c9a466cf1626da9133971a8"
        ;;
    *)
        printf 'install-toolchain.sh: unsupported platform %s/%s (supported: Darwin/arm64, Linux/x86_64, Linux/aarch64).\n' "$host_os" "$host_arch" >&2
        exit 1
        ;;
esac

if [ "$print_bin" -eq 1 ]; then
    printf '%s/blood\n' "$dest"
    exit 0
fi

is_owned_dest() {
    [ -d "$dest" ] && [ ! -L "$dest" ] \
        && [ -f "$owner_marker" ] && [ ! -L "$owner_marker" ] \
        && [ "$(cat "$owner_marker")" = "$owner_value" ]
}

check_dest_safe() {
    if [ -L "$dest" ]; then
        printf 'install-toolchain.sh: refusing to replace symlink destination: %s\n' "$dest" >&2
        exit 1
    fi
    if [ ! -e "$dest" ]; then
        return 0
    fi
    if [ ! -d "$dest" ]; then
        printf 'install-toolchain.sh: destination exists and is not a directory: %s\n' "$dest" >&2
        exit 1
    fi
    if [ -n "$(LC_ALL=C find "$dest" -mindepth 1 -maxdepth 1 -print -quit)" ] && ! is_owned_dest; then
        printf 'install-toolchain.sh: refusing to overwrite non-empty directory not managed by install-toolchain.sh: %s (remove it manually if it is an older installation)\n' "$dest" >&2
        exit 1
    fi
}

check_dest_safe

if [ "$force" -eq 0 ] \
    && is_owned_dest \
    && [ -f "$dest/blood" ] && [ -x "$dest/blood" ] \
    && [ -f "$dest/std-store/sysroot.k2" ] \
    && [ -f "$stamp" ] && [ ! -L "$stamp" ] && [ "$(cat "$stamp")" = "$expected_sha256" ]; then
    printf 'Blood %s (%s) already installed at %s\n' "$blood_ver" "$platform" "$dest/blood" >&2
    exit 0
fi

verify_sha256() {
    local expected="$1" file="$2"
    if [ "$host_os" = "Darwin" ] && command -v shasum >/dev/null 2>&1; then
        printf '%s  %s\n' "$expected" "$file" | shasum -a 256 -c - >/dev/null
    elif command -v sha256sum >/dev/null 2>&1; then
        printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >/dev/null
    elif command -v shasum >/dev/null 2>&1; then
        printf '%s  %s\n' "$expected" "$file" | shasum -a 256 -c - >/dev/null
    else
        echo "install-toolchain.sh: sha256sum or shasum is required." >&2
        exit 1
    fi
}

tar_name="blood-${blood_ver}-${platform}.tar.gz"
url="https://github.com/${blood_repo}/releases/download/${blood_tag}/${tar_name}"
dest_parent="$(dirname "$dest")"
mkdir -p "$dest_parent"
tmp_base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "${tmp_base%/}/spaceman-blood-tc.XXXXXX")"
stage="$(mktemp -d "${dest_parent}/.blood-tc-stage.XXXXXX")"
trap 'rm -rf "$work" "$stage"' EXIT

if [ -n "$local_tarball" ]; then
    [ -f "$local_tarball" ] || { printf 'install-toolchain.sh: missing tarball %s\n' "$local_tarball" >&2; exit 1; }
    archive="$local_tarball"
else
    command -v curl >/dev/null 2>&1 || { echo "install-toolchain.sh: curl is required." >&2; exit 1; }
    archive="$work/$tar_name"
    printf 'Downloading %s...\n' "$url" >&2
    curl -fsSL --retry 3 --retry-delay 2 "$url" -o "$archive"
fi

verify_sha256 "$expected_sha256" "$archive"
mkdir -p "$work/unpacked"
tar -xzf "$archive" -C "$work/unpacked"

if [ -n "$(LC_ALL=C find "$work/unpacked" -type l -print -quit)" ]; then
    echo "install-toolchain.sh: refusing unexpected symlink in toolchain archive." >&2
    exit 1
fi

src="$work/unpacked"
if [ ! -f "$src/blood" ]; then
    entries="$(find "$src" -mindepth 1 -maxdepth 1 -type d)"
    count="$(printf '%s\n' "$entries" | sed '/^$/d' | wc -l | tr -d ' ')"
    if [ "$count" = "1" ] && [ -f "$entries/blood" ]; then
        src="$entries"
    else
        echo "install-toolchain.sh: archive did not contain a blood binary at root or single subdirectory." >&2
        exit 1
    fi
fi

if [ ! -f "$src/std-store/sysroot.k2" ]; then
    echo "install-toolchain.sh: archive is missing std-store/sysroot.k2." >&2
    exit 1
fi

cp -R "$src/." "$stage/"
chmod 755 "$stage/blood"
printf '%s\n' "$expected_sha256" > "$stage/.sha256"
printf '%s\n' "$owner_value" > "$stage/$owner_name"

check_dest_safe
if [ -e "$dest" ]; then
    if is_owned_dest; then
        find -P "$dest" -type d -exec chmod u+w {} + 2>/dev/null || true
        rm -rf "$dest"
    else
        rmdir "$dest"
    fi
fi
mv "$stage" "$dest"
"$dest/blood" --version >&2
printf 'Installed Blood %s (%s) to %s/blood\n' "$blood_ver" "$platform" "$dest" >&2
