#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
cd "$SCRIPT_DIR/.."

run_panel_benchmark() {
  if [[ $# -ne 0 ]]; then
    echo "Usage: $0 panel" >&2
    exit 2
  fi

  local project_dir report_dir
  project_dir="$(pwd -P)"
  mkdir -p .artifacts/benchmarks/panel
  report_dir="$(mktemp -d "$project_dir/.artifacts/benchmarks/panel/run.XXXXXX")"
  echo "Panel benchmark report: $report_dir"

  uv run --no-build --script scripts/build_driver.py \
    preflight-source snapshot "$project_dir" "$report_dir/source.json"
  {
    swift --version
    xcodebuild -version
    sw_vers
    sysctl hw.model hw.ncpu hw.memsize
  } >"$report_dir/toolchain.log"

  RILL_PANEL_BENCHMARK_OUTPUT="$report_dir/samples.json" \
    uv run --no-build --script scripts/build_driver.py test --configuration release --test-product RillAppTests \
    --filter '^RillAppTests.RecordPanelControllerTests/testBenchmarkWarmPanelPresentation$' \
    2>&1 | tee "$report_dir/test.log"

  [[ -s "$report_dir/samples.json" ]]
  uv run --no-build --script scripts/build_driver.py \
    preflight-source verify "$project_dir" "$report_dir/source.json"
  echo "Panel benchmark completed: $report_dir"
}

if [[ ${1:-} == panel ]]; then
  shift
  run_panel_benchmark "$@"
  exit 0
fi

use_codspeed=false
preview_only=false
for argument in "$@"; do
  case "$argument" in
  --codspeed) use_codspeed=true ;;
  --preview-only) preview_only=true ;;
  *)
    echo "Usage: $0 [--codspeed] [--preview-only]" >&2
    echo "       $0 panel" >&2
    exit 1
    ;;
  esac
done

case "$(uname -s)" in
Darwin)
  compiler=(xcrun swiftc -target arm64-apple-macosx26.0)
  c_compiler=(xcrun clang -target arm64-apple-macosx26.0)
  ;;
Linux)
  if ! $preview_only; then
    echo "Linux supports --preview-only; encrypted buffer benchmarks require macOS." >&2
    exit 1
  fi
  compiler=(swiftc)
  c_compiler=(clang)
  ;;
*)
  echo "Unsupported benchmark platform: $(uname -s)" >&2
  exit 1
  ;;
esac
mkdir -p .artifacts/benchmarks
compiler+=(-swift-version 6 -package-name RillMacOS -O -g -parse-as-library)
benchmark_compiler=("${compiler[@]}")

if $use_codspeed; then
  revision=4c76dbb5b99fc4927289281c7b7ca71cc46e6836
  archive="$PWD/.artifacts/benchmarks/cache/instrument-hooks-$revision.tar.gz"
  hooks="$PWD/.artifacts/benchmarks/instrument-hooks-$revision"
  mkdir -p "$(dirname "$archive")" "$hooks"
  verify_hooks_archive() {
    echo "d7c1c8f6496cb7d1a379f35a5f4e2fbb5dbe00f5e030e7ecda26ee088d20d11b  $1" | shasum -a 256 --check
  }
  if [[ ! -f "$archive" ]] || ! verify_hooks_archive "$archive"; then
    download="$(mktemp "$archive.XXXXXX")"
    trap 'rm -f "$download"' EXIT
    curl --fail --location --proto '=https' --proto-redir '=https' --silent --show-error \
      "https://github.com/CodSpeedHQ/instrument-hooks/archive/$revision.tar.gz" \
      -o "$download"
    verify_hooks_archive "$download"
    mv "$download" "$archive"
    trap - EXIT
  fi
  tar -xzf "$archive" -C "$hooks" --strip-components=1
  # Adapt the pinned Zig output in a separate compile input. Its logger passes
  # preformatted text to printf. The two checked-arithmetic result structs need
  # uint64_t storage for Zig's helpers (uintptr_t is a distinct type on Darwin).
  sed -E \
    -e '/^static void logger_logWithPrefix.*[{]$/,/^[}]/s/printf\(([^,"]+)\);/printf("%s", \1);/' \
    -e 's/^ uintptr_t f0;$/ uint64_t f0;/' \
    "$hooks/dist/core.c" >"$hooks/dist/core-compat.c"
  "${c_compiler[@]}" -O2 -Werror=format-security -Werror=incompatible-pointer-types \
    -I "$hooks/includes" -c "$hooks/dist/core-compat.c" -o .artifacts/benchmarks/instrument-hooks.o
  benchmark_compiler+=(-D CODSPEED -import-objc-header "$hooks/includes/core.h"
    .artifacts/benchmarks/instrument-hooks.o)
fi

# Compile production modules directly, without the app's MLX graph.
"${benchmark_compiler[@]}" \
  Sources/RillCore/RecordTextFormatting.swift Benchmarks/RecordTextBenchmarks.swift \
  Benchmarks/CodSpeedResults.swift Benchmarks/CodSpeedRecorder.swift \
  -o .artifacts/benchmarks/record-text

.artifacts/benchmarks/record-text
if $preview_only; then
  exit 0
fi

modules="$PWD/.artifacts/benchmarks/modules"
mkdir -p "$modules"
# Build the persistence dependency with its upstream SwiftPM settings and the
# application's exact lock, then link those objects into the standalone workload.
# SwiftBuild puts GRDB.o and GRDB.swiftmodule in its products directory.
# Keep benchmark products separate from the signed app build.
grdb_scratch=.artifacts/build/benchmarks-grdb
grdb_build=(uv run --no-build --script scripts/build_driver.py build --configuration release --scratch-path "$grdb_scratch")
"${grdb_build[@]}" --target GRDB
grdb_products="$("${grdb_build[@]}" --show-bin-path)"
grdb_module_map="$PWD/$grdb_scratch/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"
test -f "$grdb_products/GRDB.o"
dependency_flags=(-I "$grdb_products" -Xcc "-fmodule-map-file=$grdb_module_map")
for module in RillCore RillRecords RillPersistence; do
  "${compiler[@]}" -emit-library -static -emit-module -module-name "$module" \
    -emit-module-path "$modules/$module.swiftmodule" -I "$modules" "${dependency_flags[@]}" \
    Sources/"$module"/*.swift -o "$modules/lib$module.a"
done
"${benchmark_compiler[@]}" -I "$modules" -L "$modules" "${dependency_flags[@]}" \
  "$grdb_products/GRDB.o" \
  -lRillRecords -lRillPersistence -lRillCore -lsqlite3 \
  Benchmarks/RecordBufferBenchmarks.swift Benchmarks/CodSpeedResults.swift Benchmarks/CodSpeedRecorder.swift \
  -o .artifacts/benchmarks/record-buffer

.artifacts/benchmarks/record-buffer
