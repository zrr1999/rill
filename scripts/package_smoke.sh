#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/stage_report.sh
source "$(dirname "${BASH_SOURCE[0]}")/stage_report.sh"

REPORT_LANE=release
REPORT_TITLE='app build'
WORKER_CACHE=auto
MLX_RESOURCE_BUNDLE_NAME=mlx-swift_Cmlx.bundle

verify_xcode_resource_accessor() {
  local bundle_name="$1"
  local accessor=""
  local candidate
  local accessor_root
  accessor_root="$(dirname "$(dirname "$RAW_BUILD_DIR")")/Intermediates.noindex"

  while IFS= read -r candidate; do
    if grep -Fq "let bundleName = \"$bundle_name\"" "$candidate"; then
      accessor="$candidate"
      break
    fi
  done < <(find "$accessor_root" -type f -name resource_bundle_accessor.swift -print)

  [[ -n "$accessor" ]] || error "Xcode resource accessor not found for: $bundle_name"
  grep -Fq "Bundle.main.resourceURL" "$accessor" \
    || error "Resource accessor does not support app Contents/Resources: $bundle_name"
  if grep -Fq "let buildPath =" "$accessor"; then
    error "Resource accessor contains a machine-local build path: $bundle_name"
  fi
}

assemble_package() {
  RAW_BUILD_DIR="$(locked_swift receipt "$BUILD_RESULT" --field buildDirectory)"

  info "Checking relocatable SwiftPM resource accessors..."
  verify_xcode_resource_accessor "RillMacOS_RillApp"
  verify_xcode_resource_accessor "RillMacOS_RillUI"

  info "Assembling the preflight app..."
  "$SCRIPT_DIR/assemble_app_bundle.sh" \
    --build-result "$BUILD_RESULT" \
    --app-bundle "$APP_BUNDLE" \
    --version "0.0.0" \
    --build-number "0" \
    --build-kind "preflight" \
    --source-revision "$SOURCE_REVISION" \
    --source-dirty "$SOURCE_DIRTY" \
    --version-label "0.0.0-preflight+${SOURCE_REVISION:0:12}"
}

sign_and_verify_package() {
  bash "$SCRIPT_DIR/sign_sparkle.sh" "$APP_BUNDLE" -
  if plutil -extract SUFeedURL raw -o - "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1; then
    error "A preflight app must not fetch release updates"
  fi
  codesign --force --sign - \
    "$APP_BUNDLE/Contents/Helpers/$MLX_RESOURCE_BUNDLE_NAME"
  codesign --force --options runtime --sign - \
    "$APP_BUNDLE/Contents/Helpers/RillSpeechWorker"
  uv run --no-build --script "$SCRIPT_DIR/assemble_input_method.py" \
    --sign-existing "$APP_BUNDLE/Contents/Helpers/RillInputMethod.app"
  # The ad-hoc preflight host has no team ID for library validation with Sparkle.
  codesign --force --options 0 --sign - "$APP_BUNDLE"
  codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
  "$APP_BUNDLE/Contents/Helpers/RillSpeechWorker" </dev/null

  uv run --no-build --script "$SCRIPT_DIR/validate_input_method.py" bundle \
    "$APP_BUNDLE/Contents/Helpers/RillInputMethod.app"
}

build_and_verify_dmg() {
  uv run --no-build --locked --script "$SCRIPT_DIR/build_dmg.py" "$APP_BUNDLE" "$PACKAGE_SMOKE_ROOT/Rill.dmg"
  hdiutil verify "$PACKAGE_SMOKE_ROOT/Rill.dmg"
}

archive_package() {
  info "Saving the smoke-tested app for native interaction QA..."
  mkdir -p "$RILL_PREFLIGHT_APP_DIR"
  local archive="Rill-preflight-$SOURCE_REVISION.zip"
  [[ ! -e "$RILL_PREFLIGHT_APP_DIR/$archive" && ! -L "$RILL_PREFLIGHT_APP_DIR/$archive" ]] \
    || error "Smoke-test app archive already exists: $RILL_PREFLIGHT_APP_DIR/$archive"
  ditto -c -k --sequesterRsrc --keepParent \
    "$APP_BUNDLE" "$RILL_PREFLIGHT_APP_DIR/$archive"
  (
    cd "$RILL_PREFLIGHT_APP_DIR"
    shasum -a 256 "$archive" >"$archive.sha256"
    printf 'source_revision=%s\nsource_dirty=%s\nsource_fingerprint=%s\nbuild_kind=preflight\nsigning=ad-hoc\n' \
      "$SOURCE_REVISION" "$SOURCE_DIRTY" "$SOURCE_FINGERPRINT" >"$archive.source.txt"
  )
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'app_archive=%s\n' "$archive" >>"$GITHUB_OUTPUT"
  fi
}

finish_package_smoke() {
  local status="$1"
  if [[ -n "$PACKAGE_SMOKE_ROOT" ]]; then
    rm -rf -- "$PACKAGE_SMOKE_ROOT" || status=1
  fi
  finish_report "$status"
}

case "${1-}" in
'') ;;
--clean)
  [[ "$#" -eq 1 ]] || error "Usage: $0 [--clean]"
  CLEAN_BUILD=true
  WORKER_CACHE=off
  ;;
--help | -h)
  echo "Usage: $0 [--clean]"
  exit
  ;;
*) error "Usage: $0 [--clean]" ;;
esac

cd "$PROJECT_DIR"
start_report
PACKAGE_SMOKE_ROOT=""
trap 'finish_package_smoke "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
run_stage toolchain check_toolchain
require_command codesign
if $CLEAN_BUILD; then
  run_stage clean locked_swift clean --configuration release
fi
PACKAGE_SMOKE_ROOT="$(mktemp -d)"
BUILD_RESULT="$PACKAGE_SMOKE_ROOT/build-result.json"
APP_BUNDLE="$PACKAGE_SMOKE_ROOT/Rill.app"
run_stage build locked_swift release --worker-cache "$WORKER_CACHE" --result-file "$BUILD_RESULT"
run_stage assemble assemble_package
run_stage verify sign_and_verify_package
run_stage dmg build_and_verify_dmg
run_stage working-diff check_working_diff
if [[ -n "${RILL_PREFLIGHT_APP_DIR:-}" ]]; then
  run_stage archive archive_package
fi
report_source_evidence
