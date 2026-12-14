#!/usr/bin/env bash
# Inspect the app that a user actually receives in the notarized disk image.
set -euo pipefail
if [[ $# != 4 || -z "$1" || -z "$2" || -z "$3" || -z "$4" ]]; then
  echo "Usage: $0 DMG TAG COMMIT VERIFIED_INFO_PLIST" >&2
  exit 2
fi
dmg="$1"
tag="$2"
commit="$3"
scripts="$(cd "$(dirname "$0")" && pwd -P)"
work="$(mktemp -d)"
mount="$work/volume"
attached=false
cleanup() {
  if "$attached"; then hdiutil detach -quiet "$mount" || return 1; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$mount"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$dmg"
attached=true
app="$mount/Rill.app"
info="$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$info")" == dev.zrr.Rill ]]
version="${tag#v}"
[[ "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" == "${version%%-*}" ]]
[[ "$(plutil -extract RillVersionLabel raw -o - "$info")" == "$version" ]]
[[ -x "$app/Contents/Frameworks/Sparkle.framework/Sparkle" ]]
[[ "$(plutil -extract SUFeedURL raw -o - "$info")" == https://raw.githubusercontent.com/zrr1999/rill/updates/appcast.xml ]]
[[ "$(plutil -extract RillSourceRevision raw -o - "$info")" == "$commit" ]]
[[ "$(plutil -extract RillBuildKind raw -o - "$info")" == notarized ]]
[[ "$(plutil -extract RillSourceDirty raw -o - "$info")" == false ]]
security cms -D -i "$app/Contents/embedded.provisionprofile" -o "$work/profile.plist"
codesign -d --extract-certificates="$work/signer-" "$app"
codesign -d --entitlements - --xml "$app" >"$work/signed.plist"
uv run --no-build --script "$scripts/configure_icloud_signing.py" --verify \
  "$work/profile.plist" "$work/signed.plist" dev.zrr.Rill "$work/signer-0" Production
cp "$info" "$4"
echo "Verified $tag ($commit) with production CloudKit in the notarized DMG."
