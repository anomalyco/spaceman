#!/usr/bin/env bash
# macOS build, test, offscreen preview, and Developer ID signing script for Spaceman (Blood).
#
# Usage:
#   scripts/build-macos.sh [--dev | --release | --tools | --test | --previews | --sign-only] [-- <args>]
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
    echo "build-macos.sh requires macOS (use scripts/check.sh on Linux)." >&2
    exit 1
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$script_dir/.." && pwd)"
mode="dev"
extra_args=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dev) mode="dev"; shift ;;
        --release) mode="release"; shift ;;
        --tools) mode="tools"; shift ;;
        --test) mode="test"; shift ;;
        --previews) mode="previews"; shift ;;
        --sign-only) mode="sign-only"; shift ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/build-macos.sh [--dev | --release | --tools | --test | --previews | --sign-only] [-- <args>]

Modes:
  --dev        Build isolated out/SpacemanDev.app (anomaly.spaceman.blood-dev, default).
               Signed with SPACEMAN_DEV_CODESIGN_IDENTITY (defaults to ad-hoc `-`).
  --release    Build out/spaceman-dev and out/Spaceman.app (anomaly.spaceman), then sign
               Spaceman.app with Developer ID (set SPACEMAN_RELEASE_UNSIGNED=1 to skip signing).
               Prints the built bundle path on stdout.
  --tools      Build ad-hoc signed out/spaceman-dev and print its path on stdout.
  --test       Run `blood check` and `blood test` (extra args after `--` pass to `blood test`).
  --previews   Build out/SpacemanDev.app and render offscreen 2x PNG previews into out/previews.
  --sign-only  Sign an existing out/Spaceman.app (or SPACEMAN_SIGN_BUNDLE) with Developer ID.

Environment:
  BLOOD_BIN                       Override path to the Blood compiler matching workspace.blood.
  SPACEMAN_DEV_CODESIGN_IDENTITY  Signing identity for --dev (default: `-` ad-hoc; use a local
                                  self-signed certificate to keep TCC grants across rebuilds).
  SPACEMAN_CODESIGN_IDENTITY      Developer ID Application identity for --release / --sign-only
                                  (defaults to the first Developer ID Application in Keychain).
  SPACEMAN_SIGN_BUNDLE            Bundle path override for --sign-only (default: out/Spaceman.app).
  SPACEMAN_RELEASE_UNSIGNED       Set to 1 to skip Developer ID signing in --release (used by CI).
  SPACEMAN_RELEASE_CHANNEL        Optional release channel stamped in --release (beta, stable, dev).
                                  Must be set together with SPACEMAN_RELEASE_VERSION; refused in --dev.
  SPACEMAN_RELEASE_VERSION        Optional strict SemVer 2.0.0 (no +build, <= 128 bytes) stamped into
                                  CFBundleShortVersionString in --release; requires SPACEMAN_RELEASE_CHANNEL.
  SPACEMAN_BUILD_NUMBER           Optional positive integer (^[1-9][0-9]*$) stamped into CFBundleVersion
                                  in --release; requires SPACEMAN_RELEASE_CHANNEL.
EOF
            exit 0
            ;;
        --)
            shift
            extra_args=("$@")
            break
            ;;
        *)
            echo "unknown option: $1 (try --help)" >&2
            exit 2
            ;;
    esac
done

if [ "$mode" != "sign-only" ]; then
    # shellcheck source=scripts/lib.sh
    . "$script_dir/lib.sh"
    spaceman_read_toolchain_version "$root"
fi

# Note: build/resolve functions below assign output variables instead of being
# invoked inside `$(...)`, because macOS Bash 3.2 clears `errexit` inside
# command substitutions.
resolved_identity=""
built_tools=""
built_bundle=""

validate_release_version() {
    local version="${SPACEMAN_RELEASE_VERSION:-}"
    if [ -z "$version" ]; then
        return 0
    fi
    local dev_bin="${SPACEMAN_DEV_BIN:-$root/out/spaceman-dev}"
    if [ ! -f "$dev_bin" ] || [ ! -x "$dev_bin" ]; then
        echo "missing executable spaceman-dev for version validation: $dev_bin" >&2
        exit 1
    fi
    "$dev_bin" check-version "$version" || exit 1
}

validate_release_env() {
    local target="$1"
    local unsigned="${SPACEMAN_RELEASE_UNSIGNED:-}"
    local channel="${SPACEMAN_RELEASE_CHANNEL:-}"
    local version="${SPACEMAN_RELEASE_VERSION:-}"
    local build_number="${SPACEMAN_BUILD_NUMBER:-}"

    case "$unsigned" in
        ""|1) ;;
        *)
            echo "SPACEMAN_RELEASE_UNSIGNED must be 1 or unset, not '$unsigned'." >&2
            exit 1
            ;;
    esac

    if [ "$target" = "dev" ] || [ "$target" = "previews" ]; then
        if [ -n "$channel" ] || [ -n "$version" ] || [ -n "$build_number" ]; then
            echo "SPACEMAN_RELEASE_CHANNEL, SPACEMAN_RELEASE_VERSION, and SPACEMAN_BUILD_NUMBER are not allowed for $target builds." >&2
            exit 1
        fi
        return 0
    fi

    case "$channel" in
        ""|beta|stable|dev) ;;
        *)
            echo "invalid SPACEMAN_RELEASE_CHANNEL: '$channel' (expected beta, stable, or dev)." >&2
            exit 1
            ;;
    esac

    if [ -n "$build_number" ]; then
        local build_re='^[1-9][0-9]*$'
        case "$build_number" in
            *$'\n'*)
                echo "invalid SPACEMAN_BUILD_NUMBER: '$build_number' (expected positive integer without leading zeros)." >&2
                exit 1
                ;;
        esac
        if ! (LC_ALL=C; [[ "$build_number" =~ $build_re ]]); then
            echo "invalid SPACEMAN_BUILD_NUMBER: '$build_number' (expected positive integer without leading zeros)." >&2
            exit 1
        fi
    fi

    if [ -n "$channel" ] && [ -z "$version" ]; then
        echo "SPACEMAN_RELEASE_CHANNEL requires SPACEMAN_RELEASE_VERSION." >&2
        exit 1
    fi
    if [ -z "$channel" ] && [ -n "$version" ]; then
        echo "SPACEMAN_RELEASE_VERSION requires SPACEMAN_RELEASE_CHANNEL." >&2
        exit 1
    fi
    if [ -n "$build_number" ] && [ -z "$channel" ]; then
        echo "SPACEMAN_BUILD_NUMBER requires SPACEMAN_RELEASE_CHANNEL." >&2
        exit 1
    fi
}

resolve_signing_identity() {
    local identity="${SPACEMAN_CODESIGN_IDENTITY:-}"
    if [ -z "$identity" ]; then
        local identities
        identities="$(/usr/bin/security find-identity -v -p codesigning)"
        identity="$(printf '%s\n' "$identities" \
            | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' \
            | head -n 1)"
    fi
    if [ -z "$identity" ]; then
        echo "No Developer ID Application identity found; set SPACEMAN_CODESIGN_IDENTITY (or SPACEMAN_RELEASE_UNSIGNED=1 to skip signing)." >&2
        exit 1
    fi
    case "$identity" in
        "Developer ID Application:"*) ;;
        *)
            echo "SPACEMAN_CODESIGN_IDENTITY must be a Developer ID Application identity, not '$identity'." >&2
            exit 1
            ;;
    esac
    resolved_identity="$identity"
}

build_tools_local() {
    spaceman_find_blood "$root" "build-macos.sh"
    local blood="$SPACEMAN_BLOOD_BIN"
    export BLOOD_TOOLCHAIN=local

    local deployment_target sdk_version
    deployment_target="$(/usr/bin/plutil -extract LSMinimumSystemVersion raw "$root/app/Info.plist")"
    sdk_version="$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"

    local build_dir="$root/.build/macos-tools"
    mkdir -p "$build_dir" "$root/out"
    rm -f "$build_dir/spaceman-dev" "$build_dir/spaceman-dev.deployment-target"
    cd "$root"
    "$blood" --version >&2
    "$blood" pkg fetch >&2
    "$blood" build spaceman_dev.main -o "$build_dir/spaceman-dev" >&2

    local patched="$build_dir/spaceman-dev.deployment-target"
    /usr/bin/vtool -set-build-version macos "$deployment_target" "$sdk_version" \
        -replace -output "$patched" "$build_dir/spaceman-dev"
    /bin/chmod 755 "$patched"
    /bin/mv "$patched" "$root/out/spaceman-dev"
    /usr/bin/codesign --force --sign - "$root/out/spaceman-dev"
    built_tools="$root/out/spaceman-dev"
}

build_bundle_local() {
    local flavor="$1"
    validate_release_env "$flavor"
    validate_release_version
    local release_channel="${SPACEMAN_RELEASE_CHANNEL:-}"
    local release_version="${SPACEMAN_RELEASE_VERSION:-}"
    local build_number="${SPACEMAN_BUILD_NUMBER:-}"
    spaceman_find_blood "$root" "build-macos.sh"
    local blood="$SPACEMAN_BLOOD_BIN"
    export BLOOD_TOOLCHAIN=local

    local deployment_target sdk_version
    deployment_target="$(/usr/bin/plutil -extract LSMinimumSystemVersion raw "$root/app/Info.plist")"
    sdk_version="$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"

    local build_dir="$root/.build/macos-$flavor"
    local bundle_name bundle_id display_name url_scheme
    local build_flags=()
    if [ "$flavor" = "release" ]; then
        bundle_name="Spaceman.app"
        bundle_id="anomaly.spaceman"
        display_name="Spaceman"
        url_scheme="spaceman"
        build_flags=(--release)
    else
        bundle_name="SpacemanDev.app"
        bundle_id="anomaly.spaceman.blood-dev"
        display_name="Spaceman Dev"
        url_scheme="spaceman-dev"
        build_flags=(--symbols)
    fi

    mkdir -p "$build_dir" "$root/out"
    rm -f "$build_dir/spaceman" "$build_dir/spaceman-agent" \
        "$build_dir/spaceman.deployment-target" "$build_dir/spaceman-agent.deployment-target"
    cd "$root"
    "$blood" --version >&2
    "$blood" pkg fetch >&2
    "$blood" build spaceman_cli.main -o "$build_dir/spaceman" "${build_flags[@]+"${build_flags[@]}"}" >&2
    "$blood" build spaceman_agent.main -o "$build_dir/spaceman-agent" "${build_flags[@]+"${build_flags[@]}"}" >&2

    local exe path patched
    for exe in spaceman-agent spaceman; do
        path="$build_dir/$exe"
        patched="$path.deployment-target"
        /usr/bin/vtool -set-build-version macos "$deployment_target" "$sdk_version" \
            -replace -output "$patched" "$path"
        /bin/chmod 755 "$patched"
        /bin/mv "$patched" "$path"
    done

    if [ "$flavor" = "release" ]; then
        local syms leaked
        for exe in spaceman-agent spaceman; do
            syms="$(/usr/bin/nm "$build_dir/$exe")"
            leaked="$(printf '%s\n' "$syms" | grep 'spaceman_mac_test_' || true)"
            if [ -n "$leaked" ]; then
                echo "release binary $exe retains spaceman_mac_test_ symbol(s):" >&2
                printf '%s\n' "$leaked" >&2
                exit 1
            fi
        done
    fi

    local bundle="$root/out/$bundle_name"
    local icon_output="$build_dir/AppIcon.assets"
    local icon_info="$build_dir/AppIcon-info.plist"
    rm -rf "$bundle" "$icon_output"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$icon_output"

    cp "$build_dir/spaceman-agent" "$bundle/Contents/MacOS/spaceman-agent"
    cp "$build_dir/spaceman" "$bundle/Contents/MacOS/spaceman"
    cp "$root/app/Info.plist" "$bundle/Contents/Info.plist"

    if [ "$flavor" = "dev" ]; then
        /usr/bin/plutil -replace CFBundleIdentifier -string "$bundle_id" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace CFBundleName -string "$display_name" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace CFBundleDisplayName -string "$display_name" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace CFBundleURLTypes.0.CFBundleURLName -string "$bundle_id.url" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace CFBundleURLTypes.0.CFBundleURLSchemes.0 -string "$url_scheme" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace SUEnableAutomaticChecks -bool false "$bundle/Contents/Info.plist"
    elif [ "$flavor" = "release" ] && [ -n "$release_channel" ]; then
        /usr/bin/plutil -replace CFBundleShortVersionString -string "$release_version" "$bundle/Contents/Info.plist"
        /usr/bin/plutil -replace SpacemanReleaseChannel -string "$release_channel" "$bundle/Contents/Info.plist"
        if [ -n "$build_number" ]; then
            /usr/bin/plutil -replace CFBundleVersion -string "$build_number" "$bundle/Contents/Info.plist"
        fi
    fi

    /usr/bin/xcrun actool "$root/app/AppIcon.icon" \
        --compile "$icon_output" \
        --platform macosx \
        --minimum-deployment-target "$deployment_target" \
        --app-icon AppIcon \
        --standalone-icon-behavior all \
        --output-partial-info-plist "$icon_info" \
        --output-format human-readable-text \
        --warnings \
        --notices >&2
    cp "$icon_output/AppIcon.icns" "$icon_output/Assets.car" "$bundle/Contents/Resources/"
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null

    if [ "$flavor" = "dev" ]; then
        local dev_id="${SPACEMAN_DEV_CODESIGN_IDENTITY:--}"
        /usr/bin/codesign --force --sign "$dev_id" "$bundle/Contents/MacOS/spaceman"
        /usr/bin/codesign --force --sign "$dev_id" "$bundle/Contents/MacOS/spaceman-agent"
        /usr/bin/codesign --force --sign "$dev_id" --identifier "$bundle_id" "$bundle"
        /usr/bin/codesign --verify --deep --strict "$bundle"
    fi

    built_bundle="$bundle"
}

sign_release_local() {
    local bundle="${SPACEMAN_SIGN_BUNDLE:-$root/out/Spaceman.app}"
    local identity="$1"
    if [ ! -d "$bundle" ]; then
        echo "missing bundle to sign: $bundle" >&2
        exit 1
    fi
    # Sign inside-out with hardened runtime, secure timestamp, and zero entitlements.
    /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" \
        "$bundle/Contents/MacOS/spaceman"
    /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" \
        "$bundle/Contents/MacOS/spaceman-agent"
    /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" \
        --identifier anomaly.spaceman \
        "$bundle"
    /usr/bin/codesign --verify --deep --strict "$bundle"
    local req
    req="$(/usr/bin/codesign -d -r- "$bundle" 2>&1)"
    printf '%s\n' "$req" >&2
    if /usr/bin/plutil -extract SpacemanReleaseChannel raw "$bundle/Contents/Info.plist" >/dev/null 2>&1; then
        case "$req" in
            *5NZ4Q7NXJ4*) ;;
            *)
                echo "warning: stamped bundle designated requirement does not reference 5NZ4Q7NXJ4; updating into a 5NZ4Q7NXJ4 release will change signing team and require re-granting Accessibility TCC" >&2
                ;;
        esac
    fi
    printf '%s\n' "$bundle"
}

case "$mode" in
    dev)
        build_bundle_local dev
        printf '%s\n' "$built_bundle"
        ;;
    release)
        validate_release_env release
        resolved_identity=""
        if [ "${SPACEMAN_RELEASE_UNSIGNED:-}" != "1" ]; then
            resolve_signing_identity
        fi
        build_tools_local
        printf 'built %s\n' "$built_tools" >&2
        build_bundle_local release
        if [ -n "$resolved_identity" ]; then
            SPACEMAN_SIGN_BUNDLE="$built_bundle" sign_release_local "$resolved_identity"
        else
            printf '%s\n' "$built_bundle"
        fi
        ;;
    tools)
        build_tools_local
        printf '%s\n' "$built_tools"
        ;;
    test)
        spaceman_find_blood "$root" "build-macos.sh"
        blood="$SPACEMAN_BLOOD_BIN"
        export BLOOD_TOOLCHAIN=local
        cd "$root"
        "$blood" --version >&2
        "$blood" pkg fetch
        "$blood" check
        "$blood" test "${extra_args[@]+"${extra_args[@]}"}"
        ;;
    previews)
        build_bundle_local dev
        rm -rf "$root/out/previews"
        mkdir -p "$root/out/previews"
        "$built_bundle/Contents/MacOS/spaceman-agent" \
            --render-preview all \
            --out "$root/out/previews" \
            --scale 2
        ;;
    sign-only)
        resolve_signing_identity
        sign_release_local "$resolved_identity"
        ;;
esac
