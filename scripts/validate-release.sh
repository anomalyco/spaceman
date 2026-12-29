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

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
plist="$root/app/Info.plist"
expected_bundle_id=anomaly.spaceman
expected_executables="spaceman spaceman-agent"
expected_feed_url=https://pub-6f85d683ffe0419cad0a71508904053a.r2.dev/appcast.xml
expected_sparkle_key=mIek27lttJe8cIBqVZFhh6reRKjpTx1h9ZY9OKWPtuM=

fail() {
  echo "release validation failed: $*" >&2
  exit 1
}

plist_value() {
  /usr/bin/plutil -extract "$1" raw "$2"
}

package_version() {
  sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n 1
}

agent_version=$(package_version "$root/apps/spaceman-agent/package.blood")
cli_version=$(package_version "$root/apps/spaceman-cli/package.blood")
plist_version=$(plist_value CFBundleShortVersionString "$plist")
plist_build=$(plist_value CFBundleVersion "$plist")
bundle_id=$(plist_value CFBundleIdentifier "$plist")
bundle_executable=$(plist_value CFBundleExecutable "$plist")
deployment_target=$(plist_value LSMinimumSystemVersion "$plist")
feed_url=$(plist_value SUFeedURL "$plist")
sparkle_key=$(plist_value SUPublicEDKey "$plist")
signed_feed=$(plist_value SURequireSignedFeed "$plist")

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
if /usr/bin/plutil -extract SpacemanReleaseChannel raw "$plist" >/dev/null 2>&1; then
  fail "source app/Info.plist must stay unstamped (remove SpacemanReleaseChannel)"
fi
case "$plist_build" in
  ''|*[!0-9]*) fail "CFBundleVersion must be a positive integer" ;;
  0) fail "CFBundleVersion must be greater than zero" ;;
esac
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

if [ "${1:-}" = "--metadata-only" ]; then
  [ "$#" -eq 1 ] || fail "usage: $0 --metadata-only"
  printf 'Metadata valid: version %s, bundle ID %s, declared minimum macOS %s\n' \
    "$agent_version" "$bundle_id" "$deployment_target"
  exit 0
fi

unsigned_only=0
if [ "${1:-}" = "--unsigned" ]; then
  [ "$#" -eq 2 ] || fail "usage: $0 --unsigned /path/to/Spaceman.app"
  unsigned_only=1
  bundle=$2
  archive=""
elif [ "$#" -eq 2 ]; then
  bundle=$1
  archive=$2
else
  echo "usage: $0 --metadata-only" >&2
  echo "       $0 --unsigned /path/to/Spaceman.app" >&2
  echo "       $0 /path/to/Spaceman.app /path/to/Spaceman.zip" >&2
  exit 2
fi

expected_arch=${SPACEMAN_RELEASE_ARCH:-$(uname -m)}
case "$expected_arch" in
  arm64|x86_64) ;;
  *) fail "unsupported expected architecture '$expected_arch'; set SPACEMAN_RELEASE_ARCH to arm64 or x86_64" ;;
esac

release_channel=${SPACEMAN_RELEASE_CHANNEL:-}
release_version=${SPACEMAN_RELEASE_VERSION:-}
build_number=${SPACEMAN_BUILD_NUMBER:-}
if { [ -n "$release_channel" ] && [ -z "$release_version" ]; } || \
   { [ -z "$release_channel" ] && [ -n "$release_version" ]; }; then
  fail "set both SPACEMAN_RELEASE_CHANNEL and SPACEMAN_RELEASE_VERSION, or neither"
fi
if [ -n "$build_number" ] && [ -z "$release_channel" ]; then
  fail "SPACEMAN_BUILD_NUMBER requires SPACEMAN_RELEASE_CHANNEL"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

[ -d "$bundle" ] || fail "app bundle not found: $bundle"
if [ "$unsigned_only" -eq 0 ]; then
  [ -f "$archive" ] || fail "ZIP artifact not found: $archive"
fi

expected_plist="$work/expected-Info.plist"
cp "$plist" "$expected_plist"
reported_version=$agent_version
if [ -n "$release_channel" ]; then
  /usr/bin/plutil -replace CFBundleShortVersionString -string "$release_version" "$expected_plist"
  /usr/bin/plutil -replace SpacemanReleaseChannel -string "$release_channel" "$expected_plist"
  if [ -n "$build_number" ]; then
    /usr/bin/plutil -replace CFBundleVersion -string "$build_number" "$expected_plist"
  fi
  reported_version=$release_version
fi
/usr/bin/cmp "$expected_plist" "$bundle/Contents/Info.plist" || \
  fail "built bundle Info.plist differs from expected Info.plist"
[ -s "$bundle/Contents/Resources/AppIcon.icns" ] || fail "built bundle is missing AppIcon.icns"
[ -s "$bundle/Contents/Resources/Assets.car" ] || fail "built bundle is missing Assets.car"

for executable in $expected_executables; do
  path="$bundle/Contents/MacOS/$executable"
  if [ ! -f "$path" ] || [ ! -x "$path" ]; then
    fail "missing executable: $executable"
  fi
  archs=$(/usr/bin/lipo -archs "$path")
  [ "$archs" = "$expected_arch" ] || \
    fail "$executable architecture is '$archs' (expected '$expected_arch')"
  binary_target=$(/usr/bin/vtool -show-build "$path" | awk '/minos/ { print $2; exit }')
  [ "$binary_target" = "$deployment_target" ] || \
    fail "$executable deployment target is $binary_target (Info.plist declares $deployment_target)"
  if /usr/bin/nm "$path" | grep -q 'spaceman_mac_test_'; then
    fail "$executable retains spaceman_mac_test_ symbol(s)"
  fi
  bad_libs=$(/usr/bin/otool -L "$path" | tail -n +2 | awk '{ print $1 }' | grep -Ev '^(/System/Library/|/usr/lib/)' || true)
  [ -z "$bad_libs" ] || fail "$executable links non-system library: $bad_libs"

  if [ "$unsigned_only" -eq 0 ]; then
    signature=$(/usr/bin/codesign --display --verbose=4 "$path" 2>&1) || \
      fail "$executable does not have a readable signature"
    printf '%s\n' "$signature" | grep -q '^Authority=Developer ID Application:' || \
      fail "$executable is not signed with a Developer ID Application identity"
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
printf '%s\n' "$bundle_signature" | grep -q "^Identifier=$expected_bundle_id$" || \
  fail "signed bundle identifier is incorrect"
printf '%s\n' "$bundle_signature" | grep -q 'flags=.*runtime' || \
  fail "bundle signature does not enable the hardened runtime"
printf '%s\n' "$bundle_signature" | grep -q '^Timestamp=' || \
  fail "bundle signature has no trusted timestamp"
/usr/bin/codesign --verify --deep --strict --all-architectures --verbose=2 "$bundle" || \
  fail "bundle signature verification failed"

xcrun stapler validate "$bundle" || fail "bundle has no valid stapled notarization ticket"
/usr/sbin/spctl --assess --type execute --verbose=4 "$bundle" || \
  fail "Gatekeeper rejected the bundle"

/usr/bin/unzip -tq "$archive" >/dev/null || fail "ZIP integrity check failed"
actual_contents="$work/contents.txt"
extracted="$work/extracted"
mkdir -p "$extracted"
/usr/bin/unzip -Z1 "$archive" >"$actual_contents"
if grep -Ev '^Spaceman\.app(/|$)' "$actual_contents" >/dev/null; then
  fail "ZIP contains files outside Spaceman.app"
fi
for required in \
  Spaceman.app/Contents/Info.plist \
  Spaceman.app/Contents/MacOS/spaceman \
  Spaceman.app/Contents/MacOS/spaceman-agent \
  Spaceman.app/Contents/Resources/AppIcon.icns \
  Spaceman.app/Contents/Resources/Assets.car \
  Spaceman.app/Contents/_CodeSignature/CodeResources
do
  grep -Fxq "$required" "$actual_contents" || fail "ZIP is missing $required"
done
/usr/bin/unzip -qq "$archive" -d "$extracted"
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
/usr/bin/codesign --verify --deep --strict --all-architectures --verbose=2 "$extracted/Spaceman.app" || \
  fail "packed bundle signature verification failed"
xcrun stapler validate "$extracted/Spaceman.app" || \
  fail "packed bundle has no valid stapled notarization ticket"

printf 'Release valid: version %s, macOS %s, %s, Developer ID signed, notarized, and Gatekeeper accepted\n' \
  "$reported_version" "$deployment_target" "$expected_arch"
