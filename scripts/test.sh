#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/stage_report.sh disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/stage_report.sh"

NATIVE_TESTS='RillPlatformTests|RillUITests|RillAppTests'
DESKTOP_TESTS='/testDesktop'
BENCHMARK_TESTS='/testBenchmark'
STORAGE_STRESS_TESTS='RillRuntimeTests.RecordCatalogStressTests'
PANEL_STRESS_TESTS='RillAppTests.RecordPanelControllerTests/testWarmPanelReadyToSearchWithTenThousandRecords'
REPORT_LANE=tests
REPORT_TITLE='macOS tests'
TEST_SUBCOMMAND='test'
NO_MLX=false

run_domain_swift_tests() {
  echo 'Running domain tests in parallel...'
  locked_swift "$TEST_SUBCOMMAND" --parallel --num-workers 4 --skip "$NATIVE_TESTS|$DESKTOP_TESTS|$BENCHMARK_TESTS|RillQualityEvaluations|$STORAGE_STRESS_TESTS"
}

run_native_swift_tests() {
  echo 'Running native platform, UI, and app tests without desktop interaction...'
  # Swift Testing otherwise schedules independent suites concurrently on the same main actor.
  locked_swift "$TEST_SUBCOMMAND" --skip-build --no-parallel --filter "$NATIVE_TESTS" --skip "$DESKTOP_TESTS|$BENCHMARK_TESTS|$PANEL_STRESS_TESTS"
}

run_performance_swift_tests() {
  local discovered_tests stress_filter
  discovered_tests="$(locked_swift "$TEST_SUBCOMMAND" list --skip-build)"
  for stress_filter in "$STORAGE_STRESS_TESTS" "$PANEL_STRESS_TESTS"; do
    if ! grep -E "$stress_filter" <<<"$discovered_tests" >/dev/null; then
      error "Required performance tests were not discovered: $stress_filter"
    fi
  done
  echo 'Running 10,000-record storage performance tests in a fresh serial process...'
  locked_swift "$TEST_SUBCOMMAND" --skip-build --filter "$STORAGE_STRESS_TESTS"
  echo 'Validating 10,000-record native panel presentation in a fresh serial process...'
  locked_swift "$TEST_SUBCOMMAND" --skip-build --filter "$PANEL_STRESS_TESTS"
}

# --skip-build arrives through run_stage; the direct call passes none.
# shellcheck disable=SC2120
run_desktop_swift_tests() {
  echo 'Running desktop tests; an unlocked interactive macOS session is required...'
  locked_swift "$TEST_SUBCOMMAND" "$@" --filter "$DESKTOP_TESTS" --skip "$BENCHMARK_TESTS|RillQualityEvaluations"
}

run_script_tests() (
  local suites suite
  suites="$(mktemp)"
  trap 'rm -f -- "$suites"' EXIT
  git -C "$SCRIPT_DIR" ls-files -z -- 'tests/*_test.py' 'tests/*_test.sh' >"$suites"
  [[ -s "$suites" ]] || error "No script tests found"
  while IFS= read -r -d '' suite <&3; do
    echo "Testing $suite"
    [[ -f "$SCRIPT_DIR/$suite" && ! -L "$SCRIPT_DIR/$suite" ]] || error "Invalid test file: $suite"
    case "$suite" in
    *.py) uv run --no-build --script "$SCRIPT_DIR/$suite" ;;
    *.sh) bash "$SCRIPT_DIR/$suite" ;;
    esac
  done 3<"$suites"
)

usage() {
  echo "Usage: $0 [--clean] [--desktop] [--evidence] [--no-mlx] | --desktop-only | --scripts"
}

case "${1-}" in
--scripts | --desktop-only)
  [[ "$#" -eq 1 ]] || {
    usage >&2
    exit 2
  }
  if [[ "$1" == --scripts ]]; then
    run_script_tests
  else
    # shellcheck disable=SC2119
    run_desktop_swift_tests
  fi
  exit
  ;;
esac

desktop=false
while (($#)); do
  case "$1" in
  --clean) CLEAN_BUILD=true ;;
  --desktop) desktop=true ;;
  --evidence)
    export RILL_RECORD_STRESS=1
    export RILL_UI_SNAPSHOT_DIR="$PROJECT_DIR/.artifacts/ui-renders"
    ;;
  --no-mlx)
    NO_MLX=true
    TEST_SUBCOMMAND='test-no-mlx'
    # Read by sourced scripts/stage_report.sh when writing summary.md.
    # shellcheck disable=SC2034
    REPORT_LANE=tests-no-mlx
    # shellcheck disable=SC2034
    REPORT_TITLE='macOS tests (no-mlx)'
    ;;
  --help | -h)
    usage
    exit
    ;;
  *)
    usage >&2
    exit 2
    ;;
  esac
  shift
done

cd "$PROJECT_DIR"
start_report
trap 'finish_report "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
run_stage toolchain check_toolchain
if $CLEAN_BUILD; then
  if $NO_MLX; then
    run_stage clean locked_swift clean-no-mlx
  else
    run_stage clean locked_swift clean
  fi
fi
run_stage domain-tests run_domain_swift_tests
run_stage native-tests run_native_swift_tests
if [[ "${RILL_RECORD_STRESS:-}" == 1 ]]; then
  run_stage performance-tests run_performance_swift_tests
fi
if $desktop; then
  run_stage desktop-tests run_desktop_swift_tests --skip-build
else
  info 'Desktop interaction was not tested. Use mise run test --desktop in an unlocked session.'
fi
run_stage working-diff check_working_diff
report_source_evidence
