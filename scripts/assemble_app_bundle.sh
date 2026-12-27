#!/usr/bin/env bash
#
# Assemble and validate an unsigned Rill.app from a Release product snapshot.
# This script intentionally does not build, test, sign, or invoke preflight.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"

APP_NAME="Rill"
BUNDLE_ID="dev.zrr.Rill"
APP_EXECUTABLE_PRODUCT="RillApp"
SPEECH_WORKER_PRODUCT="RillSpeechWorker"
INPUT_METHOD_PRODUCT="RillInputMethod"
MIN_MACOS="26.0"
OWN_RESOURCE_BUNDLE="RillMacOS_RillApp.bundle"
UI_RESOURCE_BUNDLE="RillMacOS_RillUI.bundle"
MLX_RESOURCE_BUNDLE="mlx-swift_Cmlx.bundle"
WORKFLOW_RESOURCES="RillMacOS_RillPlatform.bundle/Contents/Resources/BuiltinWorkflows"
PROJECT_DOCUMENTS=("LICENSE" "README.md")
THIRD_PARTY_NOTICES_NAME="THIRD_PARTY_NOTICES.md"
LOCAL_MODEL_NOTICES_NAME="LOCAL_MODEL_NOTICES.md"
PRIVACY_NOTICE_NAME="PRIVACY.md"
APP_BUNDLE_RESOURCES_ROOT="$PROJECT_DIR/Resources/AppBundle"
APP_ICON_SOURCE="$PROJECT_DIR/Resources/AppIcon/AppIcon-1024-routed-voice-cursor.png"
APP_ICON_NAME="Rill.icns"
INFO_PLIST_LOCALIZATIONS=("en" "zh-Hans")
INFO_PLIST_LOCALIZATION_KEYS=(
  "CFBundleDisplayName"
  "CFBundleName"
  "NSMicrophoneUsageDescription"
)

info() { echo "▸ $*"; }
error() {
  echo "✗ $*" >&2
  exit 1
}

NOTICES_WORK=""
cleanup_generated_notices() {
  if [[ -n "$NOTICES_WORK" && -d "$NOTICES_WORK" ]]; then
    rm -rf "$NOTICES_WORK"
  fi
}

verify_release_executable() {
  local executable="${1-}"
  local REQUIRED_ARCHITECTURE="arm64"
  local architectures=""

  [[ $# == 1 && -n "$executable" ]] || error "usage: $0 verify-executable /path/to/executable"
  command -v lipo >/dev/null 2>&1 || error "Required command not found: lipo"
  command -v xcrun >/dev/null 2>&1 || error "Required command not found: xcrun"
  [[ -f "$executable" && -x "$executable" && ! -L "$executable" ]] \
    || error "Release executable must be an executable regular non-symlink file: $executable"
  if ! architectures="$(lipo "$executable" -archs 2>&1)"; then
    error "Cannot inspect release executable architecture: $executable"
  fi
  [[ "$architectures" == "$REQUIRED_ARCHITECTURE" ]] \
    || error "Release executable must contain only arm64: $executable"

  verify_build_version() {
    local architecture="$1"
    local build_output=""
    local summary=""
    local build_command_count=""
    local platform_count=""
    local macos_platform_count=""
    local minos_count=""
    local expected_minos_count=""

    if ! build_output="$(
      xcrun vtool -arch "$architecture" -show-build "$executable" 2>&1
    )"; then
      error "Cannot inspect LC_BUILD_VERSION for $architecture: $executable"
    fi
    summary="$(
      printf '%s\n' "$build_output" | awk -v expected_minos="$MIN_MACOS" '
        $1 == "cmd" && $2 == "LC_BUILD_VERSION" { build_command_count += 1 }
        $1 == "platform" {
          platform_count += 1
          if ($2 == "MACOS") { macos_platform_count += 1 }
        }
        $1 == "minos" {
          minos_count += 1
          if ($2 == expected_minos) { expected_minos_count += 1 }
        }
        END {
          printf "%d|%d|%d|%d|%d", build_command_count, platform_count,
            macos_platform_count, minos_count, expected_minos_count
        }
      '
    )"
    IFS='|' read -r \
      build_command_count \
      platform_count \
      macos_platform_count \
      minos_count \
      expected_minos_count <<<"$summary"
    [[ "$build_command_count" == "1" ]] \
      || error "Release executable $architecture slice must contain exactly one LC_BUILD_VERSION: $executable"
    [[ "$platform_count" == "1" && "$macos_platform_count" == "1" ]] \
      || error "Release executable $architecture slice must target the macOS platform: $executable"
    [[ "$minos_count" == "1" && "$expected_minos_count" == "1" ]] \
      || error "Release executable $architecture slice must require macOS $MIN_MACOS exactly: $executable"
  }

  verify_build_version "$REQUIRED_ARCHITECTURE"
}

write_info_plist() {
  uv run --quiet --python '>=3.11' --script - "$@" <<'PY'
import base64
import os
import plistlib
import sys
from pathlib import Path

if len(sys.argv) != 9:
    print(
        "usage: assemble_app_bundle.sh write-info-plist PATH VERSION BUILD_NUMBER "
        "BUILD_KIND SOURCE_REVISION SOURCE_DIRTY VERSION_LABEL MICROPHONE_DESCRIPTION",
        file=sys.stderr,
    )
    raise SystemExit(2)
(
    path,
    version,
    build_number,
    build_kind,
    source_revision,
    source_dirty,
    version_label,
    microphone_usage_description,
) = sys.argv[1:]
payload = {
    "CFBundleDevelopmentRegion": "en",
    "CFBundleExecutable": "Rill",
    "CFBundleGetInfoString": version_label,
    "CFBundleIconFile": "Rill.icns",
    "CFBundleIdentifier": "dev.zrr.Rill",
    "CFBundleName": "Rill",
    "CFBundleDisplayName": "Rill",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build_number,
    "CFBundleInfoDictionaryVersion": "6.0",
    "LSMinimumSystemVersion": "26.0",
    "LSUIElement": True,
    "NSMicrophoneUsageDescription": microphone_usage_description,
    "NSPrincipalClass": "NSApplication",
    "RillBuildKind": build_kind,
    "RillSourceDirty": source_dirty == "true",
    "RillSourceRevision": source_revision,
    "RillVersionLabel": version_label,
}
if build_kind == "development":
    payload.update(CFBundleIdentifier="dev.zrr.Rill.Dev", CFBundleName="Rill Dev", CFBundleDisplayName="Rill Dev")
if build_kind == "notarized":
    key = os.environ.get("SPARKLE_PUBLIC_KEY", "")
    if len(base64.b64decode(key, validate=True)) != 32:
        raise SystemExit("Set SPARKLE_PUBLIC_KEY to Rill's Base64 Ed25519 public key")
    payload.update(
        SUFeedURL="https://raw.githubusercontent.com/zrr1999/rill/updates/appcast.xml",
        SUPublicEDKey=key,
        SUEnableAutomaticChecks=True,
        SUAutomaticallyUpdate=True,
        SUScheduledCheckInterval=28800,
    )
if build_kind == "preflight":
    payload["RillLaunchSmokeVersion"] = 1
try:
    with Path(path).open("wb") as output:
        plistlib.dump(payload, output, fmt=plistlib.FMT_XML, sort_keys=True)
except (OSError, ValueError) as error:
    print(f"cannot write Info.plist: {error}", file=sys.stderr)
    raise SystemExit(2)
PY
}

generate_app_icon() (
  local source_png="${1-}"
  local output_icns="${2-}"
  local rendition_renderer="$SCRIPT_DIR/render_app_icon_renditions.swift"
  local max_source_bytes=$((500 * 1024))
  local temporary_directory=""
  local iconset=""
  local source_snapshot=""
  local properties=""
  local source_bytes=""

  [[ $# == 2 && -n "$source_png" && -n "$output_icns" ]] || error "usage: $0 app-icon SOURCE_PNG OUTPUT_ICNS"
  command -v sips >/dev/null 2>&1 || error "sips is required"
  command -v iconutil >/dev/null 2>&1 || error "iconutil is required"
  command -v swift >/dev/null 2>&1 || error "Swift is required"
  [[ -f "$source_png" ]] || error "app icon source is missing: $source_png"
  [[ -f "$rendition_renderer" ]] || error "app icon rendition renderer is missing: $rendition_renderer"
  [[ ! -d "$output_icns" ]] || error "app icon output must be a file"
  mkdir -p "$(dirname "$output_icns")"
  temporary_directory="$(mktemp -d "$(dirname "$output_icns")/.rill-app-icon.XXXXXX")"
  trap 'rm -rf -- "$temporary_directory"' EXIT
  iconset="$temporary_directory/Rill.iconset"
  source_snapshot="$temporary_directory/AppIcon-1024.png"
  mkdir "$iconset"
  cp "$source_png" "$source_snapshot"
  source_bytes="$(wc -c <"$source_snapshot" | tr -d '[:space:]')"
  [[ "$source_bytes" -le "$max_source_bytes" ]] \
    || error "app icon source exceeds the 500 KiB repository limit"
  properties="$(sips -g format -g hasAlpha -g space "$source_snapshot")"
  for property in 'format: png' 'hasAlpha: no' 'space: RGB'; do
    grep -Eq "^[[:space:]]*${property}[[:space:]]*$" <<<"$properties" \
      || error "app icon source must be an opaque RGB PNG"
  done
  swift "$rendition_renderer" render "$source_snapshot" "$iconset"
  swift "$rendition_renderer" verify "$iconset"
  iconutil -c icns "$iconset" -o "$temporary_directory/Rill.icns"
  [[ -s "$temporary_directory/Rill.icns" ]] || error "iconutil did not create a non-empty ICNS file"
  mv -f -- "$temporary_directory/Rill.icns" "$output_icns"
)

render_brand_assets() (
  local source_dir="$PROJECT_DIR/Resources/AppIcon"
  local output_dir="$PROJECT_DIR/Sources/RillApp/Resources"
  local temporary_directory=""

  command -v rsvg-convert >/dev/null 2>&1 || error "rsvg-convert is required (brew install librsvg)"
  temporary_directory="$(mktemp -d "${TMPDIR:-/tmp}/rill-brand-assets.XXXXXX")"
  trap 'rm -rf -- "$temporary_directory"' EXIT
  rsvg-convert "$source_dir/Rill.svg" \
    --output "$source_dir/AppIcon-1024-routed-voice-cursor.png"
  export SOURCE_DATE_EPOCH=0
  rsvg-convert --format pdf --dpi-x 72 --dpi-y 72 \
    "$source_dir/RillMenuBar.svg" \
    --output "$output_dir/RillMenuBarTemplate.pdf"
  echo '#records-indicator { opacity: 1; }' >"$temporary_directory/records.css"
  rsvg-convert --format pdf --dpi-x 72 --dpi-y 72 \
    --stylesheet "$temporary_directory/records.css" \
    "$source_dir/RillMenuBar.svg" \
    --output "$output_dir/RillMenuBarRecordsTemplate.pdf"
  swift "$PROJECT_DIR/scripts/render_input_method_icon.swift" \
    "$output_dir/RillMenuBarTemplate.pdf" "$source_dir/RillInputMethodTemplate.tiff"
  shasum -a 256 "$source_dir/Rill.svg" \
    "$source_dir/AppIcon-1024-routed-voice-cursor.png" \
    "$source_dir/RillMenuBar.svg" \
    "$output_dir/RillMenuBarTemplate.pdf" \
    "$output_dir/RillMenuBarRecordsTemplate.pdf" \
    "$source_dir/RillInputMethodTemplate.tiff"
)

case "${1-}" in
verify-executable)
  shift
  verify_release_executable "$@"
  exit
  ;;
write-info-plist)
  shift
  write_info_plist "$@"
  exit
  ;;
app-icon)
  shift
  generate_app_icon "$@"
  exit
  ;;
render-brand)
  [[ $# == 1 ]] || error "usage: $0 render-brand"
  render_brand_assets
  exit
  ;;
esac

usage() {
  cat <<EOF
Usage: $0 (--build-dir DIR | --build-result JSON) --app-bundle PATH --version VERSION --build-number NUMBER \\
  --build-kind KIND --source-revision REVISION --source-dirty BOOL --version-label LABEL

Assembles an unsigned ${APP_NAME}.app from a Release product snapshot.
DIR must include the app's .swiftconstvalues files from the same build.
EOF
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || error "Required command not found: $1"
}

BUILD_DIR=""
BUILD_RESULT=""
CHECKOUTS_DIR="$PROJECT_DIR/.build/checkouts"
APP_BUNDLE=""
VERSION=""
BUILD_NUMBER=""
BUILD_KIND=""
SOURCE_REVISION=""
SOURCE_DIRTY=""
VERSION_LABEL=""

while [[ "$#" -gt 0 ]]; do
  case "$1" in
  --build-dir | --build-result | --checkouts-dir | --app-bundle | --version | --build-number | --build-kind | --source-revision | --source-dirty | --version-label)
    [[ "$#" -ge 2 ]] || error "Missing value for $1"
    case "$1" in
    --build-dir) BUILD_DIR="$2" ;;
    --build-result) BUILD_RESULT="$2" ;;
    --checkouts-dir) CHECKOUTS_DIR="$2" ;;
    --app-bundle) APP_BUNDLE="$2" ;;
    --version) VERSION="$2" ;;
    --build-number) BUILD_NUMBER="$2" ;;
    --build-kind) BUILD_KIND="$2" ;;
    --source-revision) SOURCE_REVISION="$2" ;;
    --source-dirty) SOURCE_DIRTY="$2" ;;
    --version-label) VERSION_LABEL="$2" ;;
    esac
    shift 2
    ;;
  --help | -h)
    usage
    exit 0
    ;;
  *)
    error "Unknown argument: $1"
    ;;
  esac
done

if [[ -n "$BUILD_RESULT" ]]; then
  [[ -z "$BUILD_DIR" ]] || error "--build-dir and --build-result are mutually exclusive"
  receipt="$(uv run --no-build --script "$SCRIPT_DIR/build_driver.py" receipt "$BUILD_RESULT" --json)"
  BUILD_DIR="$(plutil -extract productsDirectory raw -expect string -o - - <<<"$receipt")"
  CHECKOUTS_DIR="$(plutil -extract checkoutsDirectory raw -expect string -o - - <<<"$receipt")"
fi
[[ -n "$BUILD_DIR" ]] || error "--build-dir or --build-result is required"
[[ -n "$APP_BUNDLE" ]] || error "--app-bundle is required"
[[ -n "$VERSION" ]] || error "--version is required"
[[ -n "$BUILD_NUMBER" ]] || error "--build-number is required"
[[ -n "$BUILD_KIND" ]] || error "--build-kind is required"
[[ -n "$SOURCE_REVISION" ]] || error "--source-revision is required"
[[ -n "$SOURCE_DIRTY" ]] \
  || error "--source-dirty is required"
[[ -n "$VERSION_LABEL" ]] || error "--version-label is required"
[[ "$APP_BUNDLE" == *.app ]] || error "--app-bundle must end in .app"
[[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
  || error "--version must be a numeric semantic version"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || error "--build-number must be numeric"
[[ "$BUILD_KIND" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || error "--build-kind is invalid"
[[ "$SOURCE_REVISION" =~ ^[[:xdigit:]]{40,64}$ ]] || error "--source-revision is invalid"
[[ "$SOURCE_DIRTY" == "true" || "$SOURCE_DIRTY" == "false" ]] \
  || error "--source-dirty must be true or false"
[[ "$VERSION_LABEL" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]{0,127}$ ]] \
  || error "--version-label is invalid"

require_command ditto
require_command diff
require_command cmp
require_command mktemp
require_command plutil
require_command uv

for document in "${PROJECT_DOCUMENTS[@]}"; do
  [[ -s "$PROJECT_DIR/$document" ]] || error "Project document not found or empty: $document"
done

LOCAL_MODEL_NOTICES_SOURCE="$PROJECT_DIR/$LOCAL_MODEL_NOTICES_NAME"
PRIVACY_NOTICE_SOURCE="$PROJECT_DIR/$PRIVACY_NOTICE_NAME"
THIRD_PARTY_NOTICES_GENERATOR="$SCRIPT_DIR/generate_third_party_notices.py"
[[ -f "$THIRD_PARTY_NOTICES_GENERATOR" ]] \
  || error "Third-party notice generator not found: $THIRD_PARTY_NOTICES_GENERATOR"
[[ -f "$PROJECT_DIR/Package.resolved" ]] \
  || error "Package.resolved not found: $PROJECT_DIR/Package.resolved"
[[ -f "$PROJECT_DIR/scripts/third_party_notices_manifest.json" ]] \
  || error "Third-party notice manifest not found: $PROJECT_DIR/scripts/third_party_notices_manifest.json"
NOTICES_WORK="$(mktemp -d "${TMPDIR:-/tmp}/rill-third-party-notices.XXXXXX")"
trap cleanup_generated_notices EXIT
THIRD_PARTY_NOTICES_SOURCE="$NOTICES_WORK/$THIRD_PARTY_NOTICES_NAME"
uv run --script "$THIRD_PARTY_NOTICES_GENERATOR" \
  --checkouts-dir "$CHECKOUTS_DIR" \
  --output "$THIRD_PARTY_NOTICES_SOURCE"
[[ -s "$THIRD_PARTY_NOTICES_SOURCE" ]] \
  || error "Generated third-party notices not found: $THIRD_PARTY_NOTICES_SOURCE"
[[ -f "$LOCAL_MODEL_NOTICES_SOURCE" ]] \
  || error "Local model notices not found: $LOCAL_MODEL_NOTICES_SOURCE"
[[ -f "$PRIVACY_NOTICE_SOURCE" ]] \
  || error "Technical privacy notice not found: $PRIVACY_NOTICE_SOURCE"
[[ -f "$APP_ICON_SOURCE" ]] || error "App icon source not found: $APP_ICON_SOURCE"
[[ -f "$SCRIPT_DIR/render_app_icon_renditions.swift" ]] || error "App icon rendition renderer not found"

for localization in "${INFO_PLIST_LOCALIZATIONS[@]}"; do
  localized_info_source="$APP_BUNDLE_RESOURCES_ROOT/$localization.lproj/InfoPlist.strings"
  [[ -f "$localized_info_source" ]] \
    || error "Localized Info.plist strings not found: $localization"
  plutil -lint "$localized_info_source" >/dev/null \
    || error "Invalid localized Info.plist strings: $localization"
  for localized_key in "${INFO_PLIST_LOCALIZATION_KEYS[@]}"; do
    plutil -extract "$localized_key" raw -o - "$localized_info_source" >/dev/null \
      || error "Missing $localized_key in localized Info.plist strings: $localization"
  done
done

MICROPHONE_USAGE_DESCRIPTION="$(
  plutil -extract NSMicrophoneUsageDescription raw -o - \
    "$APP_BUNDLE_RESOURCES_ROOT/en.lproj/InfoPlist.strings"
)"

[[ -d "$BUILD_DIR" ]] || error "Build directory not found: $BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd -P)"

case "$APP_BUNDLE" in
/*) ;;
*) APP_BUNDLE="$PWD/$APP_BUNDLE" ;;
esac

EXECUTABLE_SOURCE="$BUILD_DIR/$APP_EXECUTABLE_PRODUCT"
SPEECH_WORKER_SOURCE="$BUILD_DIR/$SPEECH_WORKER_PRODUCT"
INPUT_METHOD_SOURCE="$BUILD_DIR/$INPUT_METHOD_PRODUCT"
[[ -x "$INPUT_METHOD_SOURCE" ]] || error "Input method executable not found: $INPUT_METHOD_SOURCE"
[[ -x "$EXECUTABLE_SOURCE" ]] \
  || error "Release executable not found or not executable: $EXECUTABLE_SOURCE"
[[ -x "$SPEECH_WORKER_SOURCE" ]] \
  || error "Speech worker not found or not executable: $SPEECH_WORKER_SOURCE"
verify_release_executable "$EXECUTABLE_SOURCE"
verify_release_executable "$SPEECH_WORKER_SOURCE"
verify_release_executable "$INPUT_METHOD_SOURCE"

shopt -s nullglob
RESOURCE_SOURCES=("$BUILD_DIR"/*.bundle)
shopt -u nullglob
[[ "${#RESOURCE_SOURCES[@]}" -gt 0 ]] || error "No SwiftPM resource bundles found in: $BUILD_DIR"

own_bundle_found=false
ui_bundle_found=false
mlx_bundle_found=false
dependency_bundle_count=0
for source_bundle in "${RESOURCE_SOURCES[@]}"; do
  bundle_name="$(basename "$source_bundle")"
  bundle_info_plist="$source_bundle/Contents/Info.plist"
  [[ -f "$bundle_info_plist" ]] \
    || error "Resource bundle is not an Xcode build product: $bundle_name"
  plutil -lint "$bundle_info_plist" >/dev/null \
    || error "Invalid resource bundle Info.plist: $bundle_name"
  if [[ "$bundle_name" == "$OWN_RESOURCE_BUNDLE" ]]; then
    own_bundle_found=true
    for localization in "${INFO_PLIST_LOCALIZATIONS[@]}"; do
      catalog="$source_bundle/Contents/Resources/$localization.lproj/Localizable.strings"
      [[ -f "$catalog" ]] || error "Required App Intents localization not found: $catalog"
      plutil -lint "$catalog" >/dev/null || error "Invalid App Intents localization: $catalog"
    done
  elif [[ "$bundle_name" == "$UI_RESOURCE_BUNDLE" ]]; then
    ui_bundle_found=true
    for localization in "${INFO_PLIST_LOCALIZATIONS[@]}"; do
      catalog="$source_bundle/Contents/Resources/$localization.lproj/Localizable.strings"
      [[ -f "$catalog" ]] || error "Required UI localization not found: $catalog"
      plutil -lint "$catalog" >/dev/null || error "Invalid UI localization: $catalog"
    done
  elif [[ "$bundle_name" == "$MLX_RESOURCE_BUNDLE" ]]; then
    mlx_bundle_found=true
    ((dependency_bundle_count += 1))
  else
    ((dependency_bundle_count += 1))
  fi
done

$own_bundle_found || error "Required app resource bundle not found: $OWN_RESOURCE_BUNDLE"
$ui_bundle_found || error "Required UI resource bundle not found: $UI_RESOURCE_BUNDLE"
$mlx_bundle_found \
  || error "Required MLX resource bundle not found: $MLX_RESOURCE_BUNDLE"

rm -rf "$APP_BUNDLE"
mkdir -p \
  "$APP_BUNDLE/Contents/MacOS" \
  "$APP_BUNDLE/Contents/Helpers" \
  "$APP_BUNDLE/Contents/Resources"

ditto "$EXECUTABLE_SOURCE" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
sparkle="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
ditto --arch arm64 "$BUILD_DIR/Sparkle.framework" "$sparkle"
# Rill runs outside the App Sandbox. The sandbox-only XPC helpers are unused.
rm -r "$sparkle/Versions/B/XPCServices" "$sparkle/XPCServices"
ditto \
  "$SPEECH_WORKER_SOURCE" \
  "$APP_BUNDLE/Contents/Helpers/$SPEECH_WORKER_PRODUCT"

uv run --no-build --script "$SCRIPT_DIR/assemble_input_method.py" --unsigned \
  --executable "$INPUT_METHOD_SOURCE" --output "$APP_BUNDLE/Contents/Helpers/RillInputMethod.app"

# Verify the exact bytes that will be signed. The build directory can be
# replaced by a concurrent build after the source checks above; validating the
# packaged destinations closes that copy-time race.
verify_release_executable \
  "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
verify_release_executable \
  "$APP_BUNDLE/Contents/Helpers/$SPEECH_WORKER_PRODUCT"

for source_bundle in "${RESOURCE_SOURCES[@]}"; do
  bundle_name="$(basename "$source_bundle")"
  if [[ "$bundle_name" == "$MLX_RESOURCE_BUNDLE" ]]; then
    # Cmlx discovers its Metal shader bundle relative to the executable that
    # loads it. RillSpeechWorker is an independent command-line helper, so its
    # MLX resources must be colocated with that helper rather than the app's
    # main Resources directory.
    resource_destination="$APP_BUNDLE/Contents/Helpers/$bundle_name"
  else
    resource_destination="$APP_BUNDLE/Contents/Resources/$bundle_name"
  fi

  ditto "$source_bundle" "$resource_destination"
  [[ -n "$(find "$resource_destination" -mindepth 1 -print -quit)" ]] \
    || error "Resource bundle is empty: $bundle_name"
done

for document in "${PROJECT_DOCUMENTS[@]}"; do
  ditto "$PROJECT_DIR/$document" "$APP_BUNDLE/Contents/Resources/$document"
  cmp -s "$PROJECT_DIR/$document" "$APP_BUNDLE/Contents/Resources/$document" \
    || error "Packaged project document differs from the repository source: $document"
done

THIRD_PARTY_NOTICES_DESTINATION="$APP_BUNDLE/Contents/Resources/$THIRD_PARTY_NOTICES_NAME"
ditto "$THIRD_PARTY_NOTICES_SOURCE" "$THIRD_PARTY_NOTICES_DESTINATION"
LOCAL_MODEL_NOTICES_DESTINATION="$APP_BUNDLE/Contents/Resources/$LOCAL_MODEL_NOTICES_NAME"
ditto "$LOCAL_MODEL_NOTICES_SOURCE" "$LOCAL_MODEL_NOTICES_DESTINATION"
PRIVACY_NOTICE_DESTINATION="$APP_BUNDLE/Contents/Resources/$PRIVACY_NOTICE_NAME"
ditto "$PRIVACY_NOTICE_SOURCE" "$PRIVACY_NOTICE_DESTINATION"
cmp -s "$PRIVACY_NOTICE_SOURCE" "$PRIVACY_NOTICE_DESTINATION" \
  || error "Packaged technical privacy notice differs from the repository source"
APP_ICON_DESTINATION="$APP_BUNDLE/Contents/Resources/$APP_ICON_NAME"
generate_app_icon "$APP_ICON_SOURCE" "$APP_ICON_DESTINATION"

for localization in "${INFO_PLIST_LOCALIZATIONS[@]}"; do
  localized_info_source="$APP_BUNDLE_RESOURCES_ROOT/$localization.lproj/InfoPlist.strings"
  localized_info_destination="$APP_BUNDLE/Contents/Resources/$localization.lproj/InfoPlist.strings"
  mkdir -p "$(dirname "$localized_info_destination")"
  ditto "$localized_info_source" "$localized_info_destination"
  # App Intents resolves LocalizedStringResource in the main app bundle.
  intents_catalog_source="$BUILD_DIR/$OWN_RESOURCE_BUNDLE/Contents/Resources/$localization.lproj/Localizable.strings"
  intents_catalog_destination="$APP_BUNDLE/Contents/Resources/$localization.lproj/Localizable.strings"
  ditto "$intents_catalog_source" "$intents_catalog_destination"
  cmp -s "$intents_catalog_source" "$intents_catalog_destination" \
    || error "App Intents localization copy does not match the release snapshot: $localization"
done

INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"
write_info_plist \
  "$INFO_PLIST" \
  "$VERSION" \
  "$BUILD_NUMBER" \
  "$BUILD_KIND" \
  "$SOURCE_REVISION" \
  "$SOURCE_DIRTY" \
  "$VERSION_LABEL" \
  "$MICROPHONE_USAGE_DESCRIPTION"

plutil -lint "$INFO_PLIST" >/dev/null

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$INFO_PLIST"
}

[[ "$(plist_value CFBundleExecutable)" == "$APP_NAME" ]] || error "Invalid CFBundleExecutable"
[[ "$(plist_value CFBundleGetInfoString)" == "$VERSION_LABEL" ]] || error "Invalid display version"
[[ "$(plist_value CFBundleIconFile)" == "$APP_ICON_NAME" ]] || error "Invalid CFBundleIconFile"
if [[ "$BUILD_KIND" == development ]]; then BUNDLE_ID="dev.zrr.Rill.Dev"; fi
[[ "$(plist_value CFBundleIdentifier)" == "$BUNDLE_ID" ]] || error "Invalid CFBundleIdentifier"
[[ "$(plist_value CFBundlePackageType)" == "APPL" ]] || error "Invalid CFBundlePackageType"
[[ "$(plist_value CFBundleShortVersionString)" == "$VERSION" ]] || error "Invalid release version"
[[ "$(plist_value CFBundleVersion)" == "$BUILD_NUMBER" ]] || error "Invalid build number"
[[ "$(plist_value RillBuildKind)" == "$BUILD_KIND" ]] || error "Invalid build kind"
[[ "$(plist_value RillSourceRevision)" == "$SOURCE_REVISION" ]] || error "Invalid source revision"
[[ "$(plutil -extract RillSourceDirty raw -o - "$INFO_PLIST")" == "$SOURCE_DIRTY" ]] \
  || error "Invalid source dirty flag"
[[ "$(plist_value RillVersionLabel)" == "$VERSION_LABEL" ]] || error "Invalid version label"
[[ "$(plist_value LSMinimumSystemVersion)" == "$MIN_MACOS" ]] || error "Invalid minimum macOS version"
[[ -x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" ]] || error "Assembled executable is not executable"
[[ -x "$APP_BUNDLE/Contents/Helpers/$SPEECH_WORKER_PRODUCT" ]] \
  || error "Assembled speech worker is not executable"
[[ -s "$APP_ICON_DESTINATION" ]] || error "Packaged app icon is missing or empty"

for source_bundle in "${RESOURCE_SOURCES[@]}"; do
  bundle_name="$(basename "$source_bundle")"
  if [[ "$bundle_name" == "$MLX_RESOURCE_BUNDLE" ]]; then
    resource_destination="$APP_BUNDLE/Contents/Helpers/$bundle_name"
    [[ ! -e "$APP_BUNDLE/Contents/Resources/$bundle_name" ]] \
      || error "MLX resource bundle must be owned by the speech worker"
  else
    resource_destination="$APP_BUNDLE/Contents/Resources/$bundle_name"
  fi

  [[ -d "$resource_destination" ]] || error "Missing copied bundle: $bundle_name"
  [[ ! -e "$APP_BUNDLE/$bundle_name" ]] || error "Resource bundle must not be placed in the app root: $bundle_name"
  plutil -lint "$resource_destination/Contents/Info.plist" >/dev/null \
    || error "Packaged resource bundle has an invalid Info.plist: $bundle_name"
  diff -qr "$source_bundle" "$resource_destination" >/dev/null \
    || error "Packaged resource bundle differs from build output: $bundle_name"
done

WORKFLOW_SOURCE="$BUILD_DIR/$WORKFLOW_RESOURCES"
WORKFLOW_DESTINATION="$APP_BUNDLE/Contents/Resources/$WORKFLOW_RESOURCES"
[[ -d "$WORKFLOW_SOURCE" && -d "$WORKFLOW_DESTINATION" ]] || error "Built-in workflow resources were not packaged"
diff -qr "$WORKFLOW_SOURCE" "$WORKFLOW_DESTINATION" >/dev/null || error "Packaged workflow resources differ from build output"
[[ -f "$THIRD_PARTY_NOTICES_DESTINATION" ]] || error "Third-party notices were not packaged"
cmp -s "$THIRD_PARTY_NOTICES_SOURCE" "$THIRD_PARTY_NOTICES_DESTINATION" \
  || error "Packaged third-party notices differ from the generated notices"
[[ -f "$LOCAL_MODEL_NOTICES_DESTINATION" ]] || error "Local model notices were not packaged"
cmp -s "$LOCAL_MODEL_NOTICES_SOURCE" "$LOCAL_MODEL_NOTICES_DESTINATION" \
  || error "Packaged local model notices differ from the reviewed source"

for localization in "${INFO_PLIST_LOCALIZATIONS[@]}"; do
  localized_info_source="$APP_BUNDLE_RESOURCES_ROOT/$localization.lproj/InfoPlist.strings"
  localized_info_destination="$APP_BUNDLE/Contents/Resources/$localization.lproj/InfoPlist.strings"
  [[ -f "$localized_info_destination" ]] \
    || error "Localized Info.plist strings were not packaged: $localization"
  plutil -lint "$localized_info_destination" >/dev/null \
    || error "Packaged localized Info.plist strings are invalid: $localization"
  cmp -s "$localized_info_source" "$localized_info_destination" \
    || error "Packaged localized Info.plist strings differ from source: $localization"
  if [[ "$BUILD_KIND" == development ]]; then
    # Localized names override Info.plist in Finder and macOS permission prompts.
    plutil -convert binary1 "$localized_info_destination"
    for key in CFBundleName CFBundleDisplayName; do
      plutil -replace "$key" -string "$(plist_value "$key")" "$localized_info_destination"
    done
  fi
done

"$APP_BUNDLE/Contents/MacOS/$APP_NAME" --validate-workflows "$WORKFLOW_DESTINATION"

extract_app_intents_metadata() (
  local const_file temporary list source_list dependency xcode_version
  local const_files=("$BUILD_DIR/"*.swiftconstvalues)
  for const_file in "${const_files[@]}"; do
    [[ -s "$const_file" ]] || error "App Intents compiler metadata was not produced"
  done
  temporary="$(mktemp -d)"
  trap 'rm -rf "$temporary"' EXIT
  list="$temporary/const-values-list"
  source_list="$temporary/source-list"
  dependency="$temporary/dependencies"
  printf '%s\n' "${const_files[@]}" >"$list"
  printf '%s\n' "$PROJECT_DIR/Sources/RillApp/RillAppIntents.swift" >"$source_list"
  xcode_version="$(xcodebuild -version | awk '/Build version/ { print $3 }')"
  xcrun appintentsmetadataprocessor \
    --output "$APP_BUNDLE/Contents/Resources" \
    --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
    --module-name RillApp \
    --sdk-root "$(xcrun --sdk "${SDKROOT:-macosx}" --show-sdk-path)" \
    --xcode-version "$xcode_version" \
    --platform-family macOS \
    --deployment-target "$MIN_MACOS" \
    --target-triple "arm64-apple-macos${MIN_MACOS}" \
    --source-file-list "$source_list" \
    --swift-const-vals-list "$list" \
    --dependency-file "$dependency" \
    --force || error "App Intents metadata extraction failed"
  [[ -d "$APP_BUNDLE/Contents/Resources/Metadata.appintents" ]] \
    || error "App Intents metadata bundle was not written"
)

extract_app_intents_metadata

info "Assembled unsigned $APP_BUNDLE (${#RESOURCE_SOURCES[@]} resource bundles; $dependency_bundle_count dependencies)"
