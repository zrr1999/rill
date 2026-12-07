#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd -P)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rill-preflight-tests.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

cat >"$TEST_ROOT/package.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$1/scripts/package_smoke.sh"
check_toolchain() { :; }
require_command() { :; }
locked_swift() {
  echo "$PACKAGE_SMOKE_ROOT" >>"$FIXTURE_TRACE"
  if [[ "$FAIL_STAGE" == build ]]; then
    echo "release fixture failed" >&2
    return 47
  fi
  [[ "$1" == release && "$5" == "$BUILD_RESULT" ]]
  echo receipt >"$BUILD_RESULT"
}
assemble_package() {
  grep -qx receipt "$BUILD_RESULT"
  mkdir "$APP_BUNDLE"
}
sign_and_verify_package() {
  if [[ "$FAIL_STAGE" == verify ]]; then return 48; fi
  echo verified >"$APP_BUNDLE/signature"
}
ditto() { cp "$5/signature" "$6"; }
run_package_smoke
SH

run_fixture() {
  local dir="$TEST_ROOT/$1" status=0
  mkdir "$dir"
  env RILL_PREFLIGHT_REPORT_DIR="$dir" RILL_PREFLIGHT_APP_DIR="$dir/app" \
    GITHUB_OUTPUT="$dir/outputs" FIXTURE_TRACE="$dir/trace" FAIL_STAGE="$1" \
    "$BASH" "$TEST_ROOT/package.sh" "$PROJECT_DIR" >"$dir/output" 2>&1 || status=$?
  [[ "$status" == "$2" ]] || {
    cat "$dir/output"
    exit 1
  }
  [[ "$(wc -l <"$dir/trace")" -eq 1 && ! -e "$(cat "$dir/trace")" ]]
}

run_fixture build 47
grep -Fq 'Result: **failed** (exit 47)' "$TEST_ROOT/build"/run.*/summary.md
grep -Fq 'release fixture failed' "$TEST_ROOT/build"/run.*/build.log
echo 'PASS: build failure preserves the report and cleans the temporary bundle'

run_fixture verify 48
grep -Fq '| verify | failed |' "$TEST_ROOT/verify"/run.*/summary.md
[[ ! -e "$TEST_ROOT/verify/app" && ! -e "$TEST_ROOT/verify/outputs" ]]
echo 'PASS: verification failure prevents archive publication'

run_fixture success 0
archive="$(sed -n 's/^app_archive=//p' "$TEST_ROOT/success/outputs")"
cd "$TEST_ROOT/success/app"
grep -qx verified "$archive"
shasum -a 256 -c "$archive.sha256"
grep -qx build_kind=preflight "$archive.source.txt"
[[ "$(awk '/\| passed \|/ {print $2}' ../run.*/summary.md | paste -sd ' ' -)" == 'toolchain build assemble verify working-diff archive' ]]
echo 'PASS: the verified app from one build is archived with its checksum and source'
