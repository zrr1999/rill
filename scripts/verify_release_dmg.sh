#!/usr/bin/env bash
# Inspect the app that a user actually receives in the notarized disk image.
set -euo pipefail
dmg="${1:?Expected Rill.dmg}"
tag="${2:?Expected release tag}"
commit="${3:?Expected source commit}"
scripts="$(cd "$(dirname "$0")" && pwd -P)"
work="$(mktemp -d)"
mount="$work/volume"
mkdir "$mount"
attached=false
cleanup() {
  if "$attached"; then hdiutil detach -quiet "$mount" || return 1; fi
  rm -rf "$work"
}
trap cleanup EXIT
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$dmg"
attached=true
app="$mount/Rill.app"
info="$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$info")" == dev.zrr.Rill ]]
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" == "${tag#v}" ]]
[[ "$(plutil -extract RillSourceRevision raw -o - "$info")" == "$commit" ]]
[[ "$(plutil -extract RillBuildKind raw -o - "$info")" == notarized ]]
[[ "$(plutil -extract RillSourceDirty raw -o - "$info")" == false ]]
security cms -D -i "$app/Contents/embedded.provisionprofile" -o "$work/profile.plist"
codesign -d --extract-certificates="$work/signer-" "$app"
codesign -d --entitlements - --xml "$app" >"$work/signed.plist"
uv run --no-build --script "$scripts/configure_icloud_signing.py" --verify \
  "$work/profile.plist" "$work/signed.plist" dev.zrr.Rill "$work/signer-0" Production
echo "Verified $tag ($commit) with production CloudKit in the notarized DMG."
