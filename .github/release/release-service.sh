#!/usr/bin/env bash
# Publishes Blood Spaceman beta builds to the Anomaly release service through
# the vendored release-client.sh, so nothing fetched at run time executes here.
# Restricted strictly to the `beta` channel with direct distribution only
# (never touches `stable`, `dev`, or Homebrew).
#
#   release-service.sh publish <dir> <notes-url>
#
# <dir> holds Spaceman-$SPACEMAN_VERSION-macos-arm64.zip, published as target
# macos-arm64 under the name Spaceman.zip. `publish` writes <dir>/manifest.json.
. "$(dirname "$0")/lib.sh"

: "${RELEASE:?Set RELEASE to the release service origin}"
: "${SPACEMAN_VERSION:?Set SPACEMAN_VERSION}"
: "${SPACEMAN_RELEASE_CHANNEL:?Set SPACEMAN_RELEASE_CHANNEL}"
[ "$RELEASE" = https://anoma.ly/release ] || die "RELEASE must be https://anoma.ly/release."
[ "$SPACEMAN_RELEASE_CHANNEL" = beta ] ||
  die "The blood branch may publish only the beta channel, not '$SPACEMAN_RELEASE_CHANNEL'."

temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
client() { RELEASE=$RELEASE bash "$(dirname "$0")/release-client.sh" "$@"; }

publish() {
  local dir=$1 notes_url=$2 zip
  zip="$dir/Spaceman-$SPACEMAN_VERSION-macos-arm64.zip"
  [ -f "$zip" ] || die "Missing $zip."

  jq -n --arg channel "$SPACEMAN_RELEASE_CHANNEL" --arg version "$SPACEMAN_VERSION" --arg notes_url "$notes_url" \
    '{channel: $channel, version: $version, distributions: [{kind: "direct"}]}
      + (if $notes_url == "" then {} else {notes_url: $notes_url} end)' > "$temporary/release.json"
  client publish --app spaceman --artifact desktop \
    --release "$temporary/release.json" --out "$dir/manifest.json" --verify-downloads \
    --target "macos-arm64=$zip=Spaceman.zip"
}

case "${1:-}" in
  publish)
    [ $# -eq 3 ] || die "Usage: release-service.sh publish <dir> <notes-url>"
    publish "$2" "$3"
    ;;
  *)
    die "Usage: release-service.sh publish <dir> <notes-url>"
    ;;
esac
