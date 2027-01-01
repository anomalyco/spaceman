#!/bin/sh
# Shared POSIX sh helpers for scripts/: toolchain discovery, Blood bootstrap,
# release environment validation, Info.plist stamping, and ZIP listing checks.
# Sourced by bash scripts (check.sh, build-macos.sh, install-toolchain.sh) and
# POSIX sh scripts (validate-release.sh). Assigns output variables directly
# instead of printing through command substitution so callers keep `set -e`
# active on macOS Bash 3.2.
# shellcheck shell=sh
# shellcheck disable=SC2034

# Reset per-shell bootstrap cache when sourced so parent-exported variables
# cannot bypass workspace.blood lookup, BLOOD_BIN validation, or pkg fetch.
SPACEMAN_BLOOD_VERSION=""
SPACEMAN_BLOOD_BIN=""
_sm_bootstrapped_root=""
_sm_bootstrapped_blood_env=""
_sm_bootstrapped_raw_blood_env=""
_sm_bootstrapped_path=""
_sm_bootstrapped_post_cwd=""
_sm_blood_fetched_root=""
_sm_blood_fetched_bin=""

# Sets `SPACEMAN_BLOOD_VERSION` from `<root>/workspace.blood` (empty if absent).
spaceman_read_toolchain_version() {
    _sm_repo_root="$1"
    SPACEMAN_BLOOD_VERSION="$(sed -n 's/^[[:space:]]*toolchain:[[:space:]]*"\([^"]*\)".*/\1/p' "$_sm_repo_root/workspace.blood" 2>/dev/null | head -n 1 || true)"
}

# Resolves the pinned Blood compiler for `<root>` into `SPACEMAN_BLOOD_BIN`,
# exiting 1 with a diagnostic if unavailable.
spaceman_find_blood() {
    _sm_repo_root="$1"
    _sm_caller="$2"
    if [ -z "${SPACEMAN_BLOOD_VERSION:-}" ]; then
        echo "$_sm_caller: could not read toolchain version from workspace.blood." >&2
        exit 1
    fi
    if [ -n "${BLOOD_BIN:-}" ]; then
        _sm_bin="$BLOOD_BIN"
        case "$_sm_bin" in
            */*) ;;
            *)
                _sm_bin="$(command -v -- "$_sm_bin" 2>/dev/null || true)"
                case "$_sm_bin" in
                    */*) ;;
                    *) _sm_bin="" ;;
                esac
                ;;
        esac
        if [ -n "$_sm_bin" ] && [ -f "$_sm_bin" ] && [ -x "$_sm_bin" ]; then
            case "$_sm_bin" in
                /*) ;;
                *)
                    _sm_dir=$(CDPATH='' cd -- "$(dirname -- "$_sm_bin")" && pwd) || exit 1
                    _sm_bin="${_sm_dir%/}/$(basename -- "$_sm_bin")"
                    ;;
            esac
            SPACEMAN_BLOOD_BIN="$_sm_bin"
            return 0
        fi
        echo "BLOOD_BIN is not an executable file: $BLOOD_BIN" >&2
        exit 1
    fi
    for _sm_candidate in \
        "$_sm_repo_root/.toolchain/blood-${SPACEMAN_BLOOD_VERSION}/blood" \
        "$HOME/.local/opt/blood-${SPACEMAN_BLOOD_VERSION}/blood" \
        "$HOME/.blood/toolchains/v${SPACEMAN_BLOOD_VERSION}/blood"
    do
        if [ -f "$_sm_candidate" ] && [ -x "$_sm_candidate" ]; then
            SPACEMAN_BLOOD_BIN="$_sm_candidate"
            return 0
        fi
    done
    _sm_candidate="$(command -v blood 2>/dev/null || true)"
    if [ -n "$_sm_candidate" ] && [ -f "$_sm_candidate" ] && [ -x "$_sm_candidate" ]; then
        _sm_got="$("$_sm_candidate" --version 2>/dev/null || true)"
        case "$_sm_got" in
            "blood ${SPACEMAN_BLOOD_VERSION} "*|"blood ${SPACEMAN_BLOOD_VERSION}")
                SPACEMAN_BLOOD_BIN="$_sm_candidate"
                return 0
                ;;
        esac
    fi
    echo "Blood v${SPACEMAN_BLOOD_VERSION} not found; run scripts/install-toolchain.sh or set BLOOD_BIN." >&2
    exit 1
}

# Resolves the pinned Blood compiler, exports BLOOD_TOOLCHAIN=local, enters
# `<root>`, and runs `blood --version` + `blood pkg fetch` (to stderr) at most
# once per shell process so callers like `build-macos.sh --release` do not
# fetch dependencies twice or pollute stdout.
spaceman_bootstrap_blood() {
    _sm_repo_root="$1"
    _sm_caller="$2"
    _sm_raw_blood_env="${BLOOD_BIN:-}"
    _sm_cwd="${PWD:-$(pwd)}"
    _sm_path="${PATH:-}"
    case "$_sm_raw_blood_env" in
        ''|/*) _sm_blood_env="$_sm_raw_blood_env" ;;
        */*) _sm_blood_env="rel:${#_sm_cwd}:${_sm_cwd}:${_sm_raw_blood_env}" ;;
        *) _sm_blood_env="cmd:${#_sm_cwd}:${_sm_cwd}:${#_sm_path}:${_sm_path}:${_sm_raw_blood_env}" ;;
    esac
    if [ "$_sm_bootstrapped_root" != "$_sm_repo_root" ] || [ -z "$SPACEMAN_BLOOD_VERSION" ]; then
        spaceman_read_toolchain_version "$_sm_repo_root"
        SPACEMAN_BLOOD_BIN=""
    fi
    _sm_need_find=0
    if [ "$_sm_bootstrapped_root" != "$_sm_repo_root" ] || [ -z "$SPACEMAN_BLOOD_BIN" ]; then
        _sm_need_find=1
    elif [ "$_sm_bootstrapped_blood_env" != "$_sm_blood_env" ]; then
        # Reuse the resolved path on a repeat call in the same shell (such as
        # build-macos.sh --release) after an earlier bootstrap cd'd into
        # _sm_repo_root, unless the caller moved elsewhere, changed BLOOD_BIN,
        # or (for a bare command name) changed PATH.
        case "$_sm_raw_blood_env" in
            ''|/*) _sm_need_find=1 ;;
            */*)
                if [ "$_sm_bootstrapped_raw_blood_env" != "$_sm_raw_blood_env" ] \
                    || [ "$_sm_cwd" != "$_sm_bootstrapped_post_cwd" ]; then
                    _sm_need_find=1
                fi
                ;;
            *)
                if [ "$_sm_bootstrapped_raw_blood_env" != "$_sm_raw_blood_env" ] \
                    || [ "$_sm_bootstrapped_path" != "$_sm_path" ] \
                    || [ "$_sm_cwd" != "$_sm_bootstrapped_post_cwd" ]; then
                    _sm_need_find=1
                fi
                ;;
        esac
    fi
    if [ "$_sm_need_find" -eq 1 ]; then
        spaceman_find_blood "$_sm_repo_root" "$_sm_caller"
        _sm_bootstrapped_root="$_sm_repo_root"
        _sm_bootstrapped_blood_env="$_sm_blood_env"
        _sm_bootstrapped_raw_blood_env="$_sm_raw_blood_env"
        _sm_bootstrapped_path="$_sm_path"
    fi
    BLOOD_TOOLCHAIN=local
    export BLOOD_TOOLCHAIN
    CDPATH='' cd -- "$_sm_repo_root" || exit 1
    _sm_bootstrapped_post_cwd="${PWD:-$(pwd)}"
    if [ "$_sm_blood_fetched_root" != "$_sm_repo_root" ] || [ "$_sm_blood_fetched_bin" != "$SPACEMAN_BLOOD_BIN" ]; then
        "$SPACEMAN_BLOOD_BIN" --version >&2 || exit 1
        "$SPACEMAN_BLOOD_BIN" pkg fetch >&2 || exit 1
        _sm_blood_fetched_root="$_sm_repo_root"
        _sm_blood_fetched_bin="$SPACEMAN_BLOOD_BIN"
    fi
}

# Returns 0 iff `<value>` is a positive ASCII decimal integer with no leading
# zeros (matches ^[1-9][0-9]*$; rejects "", "0", "00", "01", signs, newlines).
spaceman_is_positive_int() {
    case "$1" in
        ''|0*|*[!0123456789]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Returns 0 iff `<value>` is a SemVer numeric identifier (0 or [1-9][0-9]*)
# within Release v1's MAX_SAFE_INTEGER (9007199254740991 = 2^53 - 1).
_spaceman_is_safe_semver_uint() {
    case "$1" in
        0) return 0 ;;
        ''|0*|*[!0123456789]*) return 1 ;;
    esac
    if [ "${#1}" -gt 16 ]; then
        return 1
    fi
    if [ "${#1}" -eq 16 ]; then
        # Split into two 8-digit halves so 32-bit POSIX sh arithmetic is safe.
        _sm_hi=${1%????????}
        _sm_lo=${1#????????}
        while [ "${#_sm_lo}" -gt 1 ]; do
            case "$_sm_lo" in
                0*) _sm_lo=${_sm_lo#0} ;;
                *) break ;;
            esac
        done
        if [ "$_sm_hi" -gt 90071992 ]; then
            return 1
        fi
        if [ "$_sm_hi" -eq 90071992 ] && [ "$_sm_lo" -gt 54740991 ]; then
            return 1
        fi
    fi
    return 0
}

# Returns 0 iff `<value>` is strict SemVer 2.0.0 without +build metadata,
# <= 128 bytes, with every numeric identifier <= 9007199254740991 (mirrors
# vendor/release `release.is_version` without requiring a built spaceman-dev).
spaceman_is_release_version() {
    _sm_ver="$1"
    case "$_sm_ver" in
        ''|*[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-]*)
            return 1
            ;;
    esac
    # Every character is single-byte ASCII, so ${#_sm_ver} is the byte length.
    if [ "${#_sm_ver}" -gt 128 ]; then
        return 1
    fi
    case "$_sm_ver" in
        *-*)
            _sm_core=${_sm_ver%%-*}
            _sm_pre=${_sm_ver#*-}
            if [ -z "$_sm_pre" ]; then
                return 1
            fi
            ;;
        *)
            _sm_core=$_sm_ver
            _sm_pre=""
            ;;
    esac
    case "$_sm_core" in
        *.*.*.*) return 1 ;;
        *.*.*) ;;
        *) return 1 ;;
    esac
    _sm_major=${_sm_core%%.*}
    _sm_rest=${_sm_core#*.}
    _sm_minor=${_sm_rest%%.*}
    _sm_patch=${_sm_rest#*.}
    _spaceman_is_safe_semver_uint "$_sm_major" || return 1
    _spaceman_is_safe_semver_uint "$_sm_minor" || return 1
    _spaceman_is_safe_semver_uint "$_sm_patch" || return 1
    if [ -n "$_sm_pre" ]; then
        _sm_rem=$_sm_pre
        while :; do
            case "$_sm_rem" in
                *.*)
                    _sm_ident=${_sm_rem%%.*}
                    _sm_rem=${_sm_rem#*.}
                    _sm_more=1
                    ;;
                *)
                    _sm_ident=$_sm_rem
                    _sm_more=0
                    ;;
            esac
            if [ -z "$_sm_ident" ]; then
                return 1
            fi
            case "$_sm_ident" in
                *[!0123456789]*) ;;
                *) _spaceman_is_safe_semver_uint "$_sm_ident" || return 1 ;;
            esac
            if [ "$_sm_more" -eq 0 ]; then
                break
            fi
        done
    fi
    return 0
}

# Validates SPACEMAN_RELEASE_UNSIGNED, SPACEMAN_RELEASE_CHANNEL,
# SPACEMAN_RELEASE_VERSION, and SPACEMAN_BUILD_NUMBER for `<target>`
# (`release`, `dev`, or `previews`). Prints a diagnostic to stderr and returns
# 1 on invalid input.
spaceman_validate_release_env() {
    _sm_target="$1"
    _sm_unsigned="${SPACEMAN_RELEASE_UNSIGNED:-}"
    _sm_channel="${SPACEMAN_RELEASE_CHANNEL:-}"
    _sm_version="${SPACEMAN_RELEASE_VERSION:-}"
    _sm_build_number="${SPACEMAN_BUILD_NUMBER:-}"

    case "$_sm_unsigned" in
        ""|1) ;;
        *)
            echo "SPACEMAN_RELEASE_UNSIGNED must be 1 or unset, not '$_sm_unsigned'." >&2
            return 1
            ;;
    esac

    if [ "$_sm_target" = "dev" ] || [ "$_sm_target" = "previews" ]; then
        if [ -n "$_sm_channel" ] || [ -n "$_sm_version" ] || [ -n "$_sm_build_number" ]; then
            echo "SPACEMAN_RELEASE_CHANNEL, SPACEMAN_RELEASE_VERSION, and SPACEMAN_BUILD_NUMBER are not allowed for $_sm_target builds." >&2
            return 1
        fi
        return 0
    fi

    case "$_sm_channel" in
        ""|beta|stable|dev) ;;
        *)
            echo "invalid SPACEMAN_RELEASE_CHANNEL: '$_sm_channel' (expected beta, stable, or dev)." >&2
            return 1
            ;;
    esac

    if [ -n "$_sm_channel" ] && [ -z "$_sm_version" ]; then
        echo "SPACEMAN_RELEASE_CHANNEL requires SPACEMAN_RELEASE_VERSION." >&2
        return 1
    fi
    if [ -z "$_sm_channel" ] && [ -n "$_sm_version" ]; then
        echo "SPACEMAN_RELEASE_VERSION requires SPACEMAN_RELEASE_CHANNEL." >&2
        return 1
    fi
    if [ -n "$_sm_build_number" ] && [ -z "$_sm_channel" ]; then
        echo "SPACEMAN_BUILD_NUMBER requires SPACEMAN_RELEASE_CHANNEL." >&2
        return 1
    fi

    if [ -n "$_sm_version" ] && ! spaceman_is_release_version "$_sm_version"; then
        echo "invalid SPACEMAN_RELEASE_VERSION: '$_sm_version' (must be strict SemVer 2.0.0 without +build, <= 128 bytes, numeric identifiers <= 9007199254740991)." >&2
        return 1
    fi

    if [ -n "$_sm_build_number" ] && ! spaceman_is_positive_int "$_sm_build_number"; then
        echo "invalid SPACEMAN_BUILD_NUMBER: '$_sm_build_number' (expected positive integer without leading zeros)." >&2
        return 1
    fi

    return 0
}

# Reads a raw value for `<key>` from `<plist>` via plutil (macOS).
spaceman_plist_value() {
    /usr/bin/plutil -extract "$1" raw "$2"
}

# Stamps CFBundleShortVersionString, SpacemanReleaseChannel, and optional
# CFBundleVersion onto `<plist>` when `<channel>` is non-empty (macOS).
spaceman_stamp_release_plist() {
    _sm_plist="$1"
    _sm_channel="$2"
    _sm_version="$3"
    _sm_build_number="${4:-}"
    if [ -z "$_sm_channel" ]; then
        return 0
    fi
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$_sm_version" "$_sm_plist" || return 1
    /usr/bin/plutil -replace SpacemanReleaseChannel -string "$_sm_channel" "$_sm_plist" || return 1
    if [ -n "$_sm_build_number" ]; then
        /usr/bin/plutil -replace CFBundleVersion -string "$_sm_build_number" "$_sm_plist" || return 1
    fi
}

# Validates `<archive>` integrity and entry listing before extraction, writing
# `unzip -Z1` paths to `<contents_file>` and setting `SPACEMAN_UNZIP_BIN`.
# Rejects empty archives, absolute paths, `..` traversal components, entries
# outside `Spaceman.app/`, and Unix symlink entries reported by `unzip -Z`.
_sm_zip_reject_match() {
    _sm_flag="$1"
    _sm_pattern="$2"
    _sm_file="$3"
    _sm_msg="$4"
    _sm_rc=0
    LC_ALL=C grep "$_sm_flag" -e "$_sm_pattern" "$_sm_file" >/dev/null || _sm_rc=$?
    if [ "$_sm_rc" -eq 0 ]; then
        printf '%s\n' "$_sm_msg" >&2
        return 1
    fi
    if [ "$_sm_rc" -ne 1 ]; then
        printf 'failed to scan ZIP listing (grep exit %s)\n' "$_sm_rc" >&2
        return 1
    fi
    return 0
}

spaceman_validate_zip_listing() {
    _sm_archive="$1"
    _sm_contents="$2"
    case "$_sm_archive" in
        -*) _sm_archive="./$_sm_archive" ;;
    esac
    if [ -x /usr/bin/unzip ]; then
        SPACEMAN_UNZIP_BIN=/usr/bin/unzip
    else
        SPACEMAN_UNZIP_BIN="$(command -v unzip 2>/dev/null || true)"
    fi
    if [ -z "$SPACEMAN_UNZIP_BIN" ]; then
        echo "unzip is required to validate ZIP archives" >&2
        return 1
    fi
    if ! ZIPINFO='' UNZIP='' LC_ALL=C "$SPACEMAN_UNZIP_BIN" -tq "$_sm_archive" >/dev/null </dev/null; then
        echo "ZIP integrity check failed" >&2
        return 1
    fi
    if ! ZIPINFO='' UNZIP='' LC_ALL=C "$SPACEMAN_UNZIP_BIN" -Z1 "$_sm_archive" >"$_sm_contents" </dev/null; then
        echo "failed to list ZIP entries" >&2
        return 1
    fi
    if [ ! -s "$_sm_contents" ]; then
        echo "ZIP archive is empty" >&2
        return 1
    fi
    _sm_zip_reject_match -E '^/' "$_sm_contents" "ZIP contains absolute path entry" || return 1
    _sm_zip_reject_match -F "\\" "$_sm_contents" "ZIP contains backslash path entry" || return 1
    _sm_zip_reject_match -E '(^|/)\.\.(/|$)' "$_sm_contents" "ZIP contains parent-directory traversal (..) entry" || return 1
    _sm_zip_reject_match -E '(^|/)\.(/|$)|//' "$_sm_contents" "ZIP contains non-canonical (. or //) path entry" || return 1
    _sm_zip_reject_match -Ev '^Spaceman\.app/' "$_sm_contents" "ZIP contains files outside Spaceman.app" || return 1
    if ! _sm_zipinfo="$(ZIPINFO='' UNZIP='' LC_ALL=C "$SPACEMAN_UNZIP_BIN" -Z -s "$_sm_archive" </dev/null)"; then
        echo "failed to inspect ZIP entry metadata" >&2
        return 1
    fi
    _sm_rc=0
    printf '%s\n' "$_sm_zipinfo" | LC_ALL=C grep -E '^l[-rwxstST]{9}[[:space:]]' >/dev/null || _sm_rc=$?
    if [ "$_sm_rc" -eq 0 ]; then
        echo "ZIP contains symlink entry" >&2
        return 1
    fi
    if [ "$_sm_rc" -ne 1 ]; then
        printf 'failed to scan ZIP metadata (grep exit %s)\n' "$_sm_rc" >&2
        return 1
    fi
    _sm_rc=0
    printf '%s\n' "$_sm_zipinfo" | LC_ALL=C grep -E '^[bcps?][-rwxstST]{9}[[:space:]]' >/dev/null || _sm_rc=$?
    if [ "$_sm_rc" -eq 0 ]; then
        echo "ZIP contains non-regular special file entry" >&2
        return 1
    fi
    if [ "$_sm_rc" -ne 1 ]; then
        printf 'failed to scan ZIP metadata (grep exit %s)\n' "$_sm_rc" >&2
        return 1
    fi
    return 0
}
