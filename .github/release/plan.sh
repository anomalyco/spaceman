#!/usr/bin/env bash
# plan.sh: decides what a manual dispatch on the `blood` branch builds and
# whether it publishes to the `beta` channel, writing the plan to $GITHUB_OUTPUT.
#
#   check  build, sign, notarize, and verify; publish nothing. Defaults to
#          0.0.0-check.<run number> when VERSION is empty.
#   beta   publish an explicit strict SemVer 2.0.0 prerelease (for example
#          0.4.0-beta.1, no +build metadata) to spaceman/desktop/beta. Never
#          touches stable, dev, v* tags, or Homebrew.
#
# Unlike the Rust `dev` branch, Blood's Release v1 updater checks that the
# bundle's CFBundleShortVersionString equals the manifest version, so
# bundle-version is always $version.
#
# Environment: EVENT, REF_NAME, CHANNEL, VERSION, SHA, GITHUB_SHA,
# GITHUB_RUN_NUMBER, GITHUB_OUTPUT, GITHUB_STEP_SUMMARY.
. "$(dirname "$0")/lib.sh"

[ -n "${SHA:-}" ] && [ "$SHA" = "${GITHUB_SHA:-}" ] ||
  die "The checked-out commit ${SHA:-} is not this run's commit ${GITHUB_SHA:-}."
[ "${REF_NAME:-}" = blood ] || die "Blood releases run from blood, not ${REF_NAME:-}."
[ "${EVENT:-}" = workflow_dispatch ] || die "Blood releases are manual workflow_dispatch only."
[ -f scripts/install-toolchain.sh ] || die "Missing scripts/install-toolchain.sh."
[ -f app/Info.plist ] || die "Missing app/Info.plist."
if grep -q '<key>SpacemanReleaseChannel</key>' app/Info.plist; then
  die "Source app/Info.plist must stay unstamped."
fi

[[ "${GITHUB_RUN_NUMBER:-}" =~ ^[1-9][0-9]*$ ]] ||
  die "Invalid GITHUB_RUN_NUMBER: '${GITHUB_RUN_NUMBER:-}'."

# Strict SemVer 2.0.0 prerelease without +build metadata (numeric identifiers
# have no leading zeros). build-macos.sh also runs `spaceman-dev check-version`.
semver_pre_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-((0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)$'

version="${VERSION:-}"
case "${CHANNEL:-}" in
  beta)
    [ -n "$version" ] || die "A beta release requires an explicit prerelease version (for example 0.4.0-beta.1)."
    ;;
  check)
    if [ -z "$version" ]; then
      version="0.0.0-check.$GITHUB_RUN_NUMBER"
    fi
    ;;
  *)
    die "Unknown channel '${CHANNEL:-}' (expected check or beta)."
    ;;
esac

if [ "${#version}" -gt 128 ] || [[ "$version" == *$'\n'* ]] || ! (LC_ALL=C; [[ "$version" =~ $semver_pre_re ]]); then
  die "Version '$version' must be a strict SemVer 2.0.0 prerelease without +build metadata (for example 0.4.0-beta.1)."
fi

{
  echo "version=$version"
  echo "bundle-version=$version"
  echo "build-number=$GITHUB_RUN_NUMBER"
  echo "channel=$CHANNEL"
  echo "release-channel=beta"
  echo "service=https://anoma.ly/release"
  echo "notes-url=https://anoma.ly/spaceman/blood/"
} >> "$GITHUB_OUTPUT"
echo "Releasing Spaceman $version ($CHANNEL, build $GITHUB_RUN_NUMBER) from $SHA." >> "$GITHUB_STEP_SUMMARY"
