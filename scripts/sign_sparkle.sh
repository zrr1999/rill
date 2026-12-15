#!/usr/bin/env bash
# Re-sign Sparkle inside out with the same identity as its host.
set -euo pipefail
if [[ $# != 2 || -z "$1" || -z "$2" ]]; then
  echo "Usage: $0 APP_BUNDLE SIGNING_IDENTITY" >&2
  exit 2
fi
framework="$1/Contents/Frameworks/Sparkle.framework"
identity="$2"
options=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" ]]; then options+=(--timestamp); fi
codesign "${options[@]}" "$framework/Versions/B/Autoupdate"
codesign "${options[@]}" "$framework/Versions/B/Updater.app"
codesign "${options[@]}" "$framework"
