#!/usr/bin/env bash
# Exercise the shipped plist writer and signer with an ephemeral Ed25519 key.
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
image="$work/Rill.dmg"
info="$work/Info.plist"
printf 'test disk image' >"$image"
read -r seed public_key < <(xcrun swift -e '
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())')
export SPARKLE_PUBLIC_KEY="$public_key"
write_info() {
  bash scripts/assemble_app_bundle.sh write-info-plist "$info" 1.2.3 42 "$1" abcd false "$2" Test
}
sign_image() {
  SPARKLE_PRIVATE_KEY="$1" xcrun swift -swift-version 6 scripts/sign_update.swift "$image" "$info" >"$work/appcast.xml"
}
for kind in preflight local development; do
  write_info "$kind" 1.2.3
  if plutil -extract SUFeedURL raw -o - "$info" >/dev/null 2>&1; then exit 1; fi
  if [[ "$kind" == development ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$info")" == dev.zrr.Rill.Dev ]]
    [[ "$(plutil -extract CFBundleDisplayName raw -o - "$info")" == "Rill Dev" ]]
  else
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$info")" == dev.zrr.Rill ]]
  fi
done
if SPARKLE_PUBLIC_KEY='' write_info notarized 1.2.3 2>/dev/null; then exit 1; fi
write_info notarized 1.2.3
[[ "$(plutil -extract SUFeedURL raw -o - "$info")" == https://raw.githubusercontent.com/zrr1999/rill/updates/appcast.xml ]]
[[ "$(plutil -extract SUScheduledCheckInterval raw -o - "$info")" == 28800 ]]
if sign_image "$public_key" 2>/dev/null; then exit 1; fi
sign_image "$seed"
if grep -q 'sparkle:channel' "$work/appcast.xml"; then exit 1; fi
write_info notarized 1.2.3-nightly.20261212.42
sign_image "$seed"
grep -q '<sparkle:channel>nightly</sparkle:channel>' "$work/appcast.xml"
signature="$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$work/appcast.xml")"
xcrun swift -e '
import CryptoKit
import Foundation
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: CommandLine.arguments[1])!)
let signature = Data(base64Encoded: CommandLine.arguments[2])!
let image = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
guard key.isValidSignature(signature, for: image), !key.isValidSignature(signature, for: image + Data([0])) else { exit(1) }
' "$public_key" "$signature" "$image"
