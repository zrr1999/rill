#!/usr/bin/env bash
# Re-sign Sparkle inside out with the same identity as its host.
set -euo pipefail
framework="${1:?App bundle}/Contents/Frameworks/Sparkle.framework"
identity="${2:?Signing identity}"
options=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" ]]; then options+=(--timestamp); fi
codesign "${options[@]}" "$framework/Versions/B/Autoupdate"
codesign "${options[@]}" "$framework/Versions/B/Updater.app"
codesign "${options[@]}" "$framework"
