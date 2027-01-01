#!/bin/sh
# Validates Spaceman release metadata, unsigned CI bundles, and signed/notarized ZIP artifacts.
#
# Usage:
#   scripts/validate-release.sh --metadata-only
#   scripts/validate-release.sh --unsigned /path/to/Spaceman.app
#   scripts/validate-release.sh /path/to/Spaceman.app /path/to/Spaceman.zip
#
# When SPACEMAN_RELEASE_CHANNEL is set (with SPACEMAN_RELEASE_VERSION and optional
# SPACEMAN_BUILD_NUMBER), the bundle's Info.plist is compared against app/Info.plist
# stamped with those exact keys; otherwise it must match app/Info.plist verbatim.
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH='' cd -- "$script_dir/.." && pwd)
plist="$root/app/Info.plist"
expected_bundle_id=anomaly.spaceman
expected_executables="spaceman spaceman-agent"
expected_feed_url=https://pub-6f85d683ffe0419cad0a71508904053a.r2.dev/appcast.xml
expected_sparkle_key=mIek27lttJe8cIBqVZFhh6reRKjpTx1h9ZY9OKWPtuM=

# shellcheck source=scripts/lib.sh
. "$script_dir/lib.sh"

fail() {
  echo "release validation failed: $*" >&2
  exit 1
}

package_version() {
  sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n 1
}

metadata_only=0
unsigned_only=0
bundle=""
archive=""
if [ "${1:-}" = "--metadata-only" ]; then
  [ "$#" -eq 1 ] || fail "usage: $0 --metadata-only"
  metadata_only=1
elif [ "${1:-}" = "--unsigned" ]; then
  [ "$#" -eq 2 ] || fail "usage: $0 --unsigned /path/to/Spaceman.app"
  unsigned_only=1
  bundle=$2
elif [ "$#" -eq 2 ]; then
  bundle=$1
  archive=$2
else
  echo "usage: $0 --metadata-only" >&2
  echo "       $0 --unsigned /path/to/Spaceman.app" >&2
  echo "       $0 /path/to/Spaceman.app /path/to/Spaceman.zip" >&2
  exit 2
fi

spaceman_validate_release_env release || fail "invalid release environment"
release_channel=${SPACEMAN_RELEASE_CHANNEL:-}
release_version=${SPACEMAN_RELEASE_VERSION:-}
build_number=${SPACEMAN_BUILD_NUMBER:-}

expected_team_id=""
if [ "$metadata_only" -eq 0 ] && [ "$unsigned_only" -eq 0 ]; then
  expected_team_id="5NZ4Q7NXJ4"
  if [ -n "${SPACEMAN_TEAM_ID:-}" ] && [ "$SPACEMAN_TEAM_ID" != "$expected_team_id" ]; then
    fail "SPACEMAN_TEAM_ID '$SPACEMAN_TEAM_ID' does not match expected team $expected_team_id"
  fi
fi

work=""
actual_contents=""
expected_arch=""
if [ "$metadata_only" -eq 0 ]; then
  expected_arch=${SPACEMAN_RELEASE_ARCH:-$(uname -m)}
  case "$expected_arch" in
    arm64|x86_64) ;;
    *) fail "unsupported expected architecture '$expected_arch'; set SPACEMAN_RELEASE_ARCH to arm64 or x86_64" ;;
  esac

  cleanup_work() {
    if [ -n "$work" ]; then
      rm -rf "$work"
      work=""
    fi
  }
  trap 'cleanup_work' EXIT
  trap 'cleanup_work; exit 129' HUP
  trap 'cleanup_work; exit 130' INT
  trap 'cleanup_work; exit 143' TERM
  work=$(mktemp -d)

  [ -d "$bundle" ] || fail "app bundle not found: $bundle"
  if [ "$unsigned_only" -eq 0 ]; then
    [ -f "$archive" ] || fail "ZIP artifact not found: $archive"
    actual_contents="$work/contents.txt"
    spaceman_validate_zip_listing "$archive" "$actual_contents" || \
      fail "ZIP listing validation failed"
  fi
fi

agent_version=$(package_version "$root/apps/spaceman-agent/package.blood")
cli_version=$(package_version "$root/apps/spaceman-cli/package.blood")
plist_version=$(spaceman_plist_value CFBundleShortVersionString "$plist")
plist_build=$(spaceman_plist_value CFBundleVersion "$plist")
bundle_id=$(spaceman_plist_value CFBundleIdentifier "$plist")
bundle_executable=$(spaceman_plist_value CFBundleExecutable "$plist")
deployment_target=$(spaceman_plist_value LSMinimumSystemVersion "$plist")
feed_url=$(spaceman_plist_value SUFeedURL "$plist")
sparkle_key=$(spaceman_plist_value SUPublicEDKey "$plist")
signed_feed=$(spaceman_plist_value SURequireSignedFeed "$plist")

[ -n "$agent_version" ] || fail "apps/spaceman-agent/package.blood version is missing"
[ -n "$cli_version" ] || fail "apps/spaceman-cli/package.blood version is missing"
[ "$agent_version" = "$plist_version" ] || \
  fail "spaceman-agent version $agent_version does not match Info.plist version $plist_version"
[ "$cli_version" = "$plist_version" ] || \
  fail "spaceman-cli version $cli_version does not match Info.plist version $plist_version"
[ "$bundle_id" = "$expected_bundle_id" ] || \
  fail "unexpected bundle identifier $bundle_id (expected $expected_bundle_id)"
[ "$bundle_executable" = spaceman-agent ] || \
  fail "source Info.plist has an unexpected main executable"
if spaceman_plist_value SpacemanReleaseChannel "$plist" >/dev/null 2>&1; then
  fail "source app/Info.plist must stay unstamped (remove SpacemanReleaseChannel)"
fi
spaceman_is_positive_int "$plist_build" || \
  fail "CFBundleVersion must be a positive integer without leading zeros (got '$plist_build')"
[ -n "$deployment_target" ] || fail "Info.plist does not declare LSMinimumSystemVersion"
[ "$feed_url" = "$expected_feed_url" ] || fail "Info.plist has an unexpected Sparkle feed"
[ "$sparkle_key" = "$expected_sparkle_key" ] || fail "Info.plist has an unexpected Sparkle public key"
[ "$signed_feed" = true ] || fail "Info.plist does not require signed Sparkle feeds"
/usr/bin/plutil -lint "$plist" >/dev/null || fail "source Info.plist is invalid"
[ -s "$root/app/update-requirement.txt" ] || fail "app/update-requirement.txt is missing or empty"
if [ -f "$root/.github/release/update-requirement.txt" ]; then
  /usr/bin/cmp -s "$root/.github/release/update-requirement.txt" "$root/app/update-requirement.txt" || \
    fail "app/update-requirement.txt differs from .github/release/update-requirement.txt"
fi

if [ "$metadata_only" -eq 1 ]; then
  printf 'Metadata valid: version %s, bundle ID %s, declared minimum macOS %s\n' \
    "$agent_version" "$bundle_id" "$deployment_target"
  exit 0
fi

expected_plist="$work/expected-Info.plist"
cp "$plist" "$expected_plist"
reported_version=$agent_version
if [ -n "$release_channel" ]; then
  spaceman_stamp_release_plist "$expected_plist" "$release_channel" "$release_version" "$build_number" || \
    fail "failed to stamp expected Info.plist"
  reported_version=$release_version
fi
/usr/bin/cmp "$expected_plist" "$bundle/Contents/Info.plist" || \
  fail "built bundle Info.plist differs from expected Info.plist"
[ -s "$bundle/Contents/Resources/AppIcon.icns" ] || fail "built bundle is missing AppIcon.icns"
[ -s "$bundle/Contents/Resources/Assets.car" ] || fail "built bundle is missing Assets.car"

update_req=""
if [ "$unsigned_only" -eq 0 ]; then
  [ -f "$root/app/update-requirement.txt" ] || fail "app/update-requirement.txt is missing"
  update_req=$(cat "$root/app/update-requirement.txt") || fail "failed to read app/update-requirement.txt"
  [ -n "$update_req" ] || fail "app/update-requirement.txt is empty"
fi

for executable in $expected_executables; do
  path="$bundle/Contents/MacOS/$executable"
  if [ ! -f "$path" ] || [ ! -x "$path" ]; then
    fail "missing executable: $executable"
  fi
  archs=$(/usr/bin/lipo -archs "$path") || fail "failed to inspect architectures for $executable"
  [ "$archs" = "$expected_arch" ] || \
    fail "$executable architecture is '$archs' (expected '$expected_arch')"
  vtool_output=$(/usr/bin/vtool -show-build "$path") || \
    fail "failed to inspect build version for $executable"
  binary_target=$(printf '%s\n' "$vtool_output" | awk '/minos/ { print $2; exit }')
  [ "$binary_target" = "$deployment_target" ] || \
    fail "$executable deployment target is $binary_target (Info.plist declares $deployment_target)"
  nm_output=$(/usr/bin/nm "$path") || fail "failed to inspect symbols for $executable"
  if printf '%s\n' "$nm_output" | grep -q 'spaceman_mac_test_'; then
    fail "$executable retains spaceman_mac_test_ symbol(s)"
  fi
  otool_output=$(/usr/bin/otool -L "$path") || \
    fail "failed to inspect linked libraries for $executable"
  bad_libs=$(printf '%s\n' "$otool_output" | tail -n +2 | awk '{ print $1 }' | grep -Ev '^(/System/Library/|/usr/lib/)' || true)
  [ -z "$bad_libs" ] || fail "$executable links non-system library: $bad_libs"

  if [ "$unsigned_only" -eq 0 ]; then
    signature=$(/usr/bin/codesign --display --verbose=4 "$path" 2>&1) || \
      fail "$executable does not have a readable signature"
    printf '%s\n' "$signature" | grep -q '^Authority=Developer ID Application:' || \
      fail "$executable is not signed with a Developer ID Application identity"
    printf '%s\n' "$signature" | LC_ALL=C grep -Fxq "TeamIdentifier=$expected_team_id" || \
      fail "$executable is not signed by team $expected_team_id"
    printf '%s\n' "$signature" | grep -q 'flags=.*runtime' || \
      fail "$executable signature does not enable the hardened runtime"
    printf '%s\n' "$signature" | grep -q '^Timestamp=' || \
      fail "$executable signature has no trusted timestamp"
    /usr/bin/codesign --verify --strict --all-architectures --verbose=2 "$path" || \
      fail "$executable signature verification failed"
  fi
done

if [ "$unsigned_only" -eq 1 ]; then
  printf 'Unsigned bundle valid: version %s, macOS %s, %s\n' \
    "$reported_version" "$deployment_target" "$expected_arch"
  exit 0
fi

bundle_signature=$(/usr/bin/codesign --display --verbose=4 "$bundle" 2>&1) || \
  fail "bundle does not have a readable signature"
printf '%s\n' "$bundle_signature" | grep -q '^Authority=Developer ID Application:' || \
  fail "bundle is not signed with a Developer ID Application identity"
printf '%s\n' "$bundle_signature" | LC_ALL=C grep -Fxq "TeamIdentifier=$expected_team_id" || \
  fail "bundle is not signed by team $expected_team_id"
printf '%s\n' "$bundle_signature" | grep -q "^Identifier=$expected_bundle_id$" || \
  fail "signed bundle identifier is incorrect"
printf '%s\n' "$bundle_signature" | grep -q 'flags=.*runtime' || \
  fail "bundle signature does not enable the hardened runtime"
printf '%s\n' "$bundle_signature" | grep -q '^Timestamp=' || \
  fail "bundle signature has no trusted timestamp"
/usr/bin/codesign --verify --deep --strict --all-architectures --verbose=2 -R "=$update_req" "$bundle" || \
  fail "bundle signature verification failed"

xcrun stapler validate "$bundle" || fail "bundle has no valid stapled notarization ticket"
/usr/sbin/spctl --assess --type execute --verbose=4 "$bundle" || \
  fail "Gatekeeper rejected the bundle"

for required in \
  Spaceman.app/Contents/Info.plist \
  Spaceman.app/Contents/MacOS/spaceman \
  Spaceman.app/Contents/MacOS/spaceman-agent \
  Spaceman.app/Contents/Resources/AppIcon.icns \
  Spaceman.app/Contents/Resources/Assets.car \
  Spaceman.app/Contents/_CodeSignature/CodeResources
do
  LC_ALL=C grep -Fxq "$required" "$actual_contents" || fail "ZIP is missing $required"
done
extracted="$work/extracted"
mkdir -p "$extracted"
archive_arg="$archive"
case "$archive_arg" in
  -*) archive_arg="./$archive_arg" ;;
esac
ZIPINFO='' UNZIP='' LC_ALL=C "$SPACEMAN_UNZIP_BIN" -qq "$archive_arg" -d "$extracted" </dev/null || \
  fail "failed to extract ZIP archive"
extracted_links=$(find "$extracted" -type l -print) || \
  fail "failed to scan extracted ZIP for symlinks"
[ -z "$extracted_links" ] || fail "extracted ZIP contains symlink entry: $extracted_links"
for relative_path in \
  Contents/CodeResources \
  Contents/Info.plist \
  Contents/MacOS/spaceman \
  Contents/MacOS/spaceman-agent \
  Contents/Resources/AppIcon.icns \
  Contents/Resources/Assets.car \
  Contents/_CodeSignature/CodeResources
do
  /usr/bin/cmp "$bundle/$relative_path" "$extracted/Spaceman.app/$relative_path" || \
    fail "packed $relative_path differs from the validated bundle"
done
packed_signature=$(/usr/bin/codesign --display --verbose=4 "$extracted/Spaceman.app" 2>&1) || \
  fail "packed bundle does not have a readable signature"
printf '%s\n' "$packed_signature" | LC_ALL=C grep -Fxq "TeamIdentifier=$expected_team_id" || \
  fail "packed bundle is not signed by team $expected_team_id"
/usr/bin/codesign --verify --deep --strict --all-architectures --verbose=2 -R "=$update_req" "$extracted/Spaceman.app" || \
  fail "packed bundle signature verification failed"
xcrun stapler validate "$extracted/Spaceman.app" || \
  fail "packed bundle has no valid stapled notarization ticket"

printf 'Release valid: version %s, macOS %s, %s, Developer ID signed, notarized, and Gatekeeper accepted\n' \
  "$reported_version" "$deployment_target" "$expected_arch"
