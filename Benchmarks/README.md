# Performance benchmarks

Quality evaluation corpora and manual CE belong to [Evals](../Evals/README.md).
Paired ASR performance reports use `mise exec -- uv run --locked --project tools rill-bench-asr --target METRIC`;
see the [ASR run contract](../docs/asr-evaluation.md).

The suite runs production Record code with synthetic, offline data. It does not
read user clipboard contents, recordings, files, Keychain keys or network services.

| Workload | Batch | CI role |
| --- | --- | --- |
| Plain text / Markdown | 10,000 `RecordTextFormatting.previewText` calls | Linux CPU simulation |
| Long Unicode | 1,000 grapheme-safe long-text previews | Linux CPU simulation |
| Stack / Queue enqueue | Insert 10,000 pending entries through `RecordStore` into AES-GCM SQLite | macOS correctness validation |
| Stack / Queue select | Select the next item 10,000 times with 10,000 entries pending | macOS correctness validation |
| Stack / Queue output | Begin and commit 10,000 entries, draining the container | macOS correctness validation |
| Native panel | Open a panel backed by 10,000 summaries | macOS correctness validation; explicit Release measurement |

Every workload checks its results. Buffer validation checks ordering, exact entry
identity, and restoration of the full and drained catalog. It sends no text to
other applications. GitHub-hosted macOS timing varies with runner load, so that
job runs without CodSpeed and makes no performance comparison. Its latency and
memory logs are diagnostics, not evidence of a regression or improvement.

## Run locally

Build and validate the Record CPU and storage workloads on macOS:

```sh
mise exec -- scripts/build_benchmarks.sh
```

Build and measure the portable preview workloads on Linux:

```sh
mise exec -- scripts/build_benchmarks.sh --codspeed --preview-only
codspeed run --mode simulation -- .artifacts/benchmarks/record-text
```

The build script compiles production code with optimization, without the app's
MLX dependency graph. Linux builds require `--preview-only`: encrypted storage
still depends on macOS APIs. The macOS-only `renderedMarkdown` attributed-text
API is excluded on Linux; both platforms run the same production `previewText`
implementation and validate the same expected outputs.

`--codspeed` verifies the SHA-256 of the [pinned archive](../scripts/build_benchmarks.sh)
and links [instrument-hooks](https://github.com/CodSpeedHQ/instrument-hooks) only
into the benchmark binary. The archive includes its MIT and Apache-2.0 licenses.
The build compiles a separate copy of the generated C so the logger prints
preformatted lines as data and the overflow helpers receive `uint64_t` storage.
When updating the pin, check both Linux and macOS and drop each adaptation
once the original source compiles cleanly.

The custom harness follows CodSpeed's supported C interface. Preview hooks
surround one batch after one warmup; URI construction, aggregate validation and
logging stay outside the window. Each preview checks its result inside the
workload. No walltime samples or walltime result JSON are emitted by this suite.

`mise exec -- scripts/build_benchmarks.sh` needs neither the download nor a CodSpeed login. GitHub Actions runs the preview separately; `mise run test` exercises buffer behavior through the Runtime tests.

## Native panel measurement

`mise run test --evidence` sets `RILL_RECORD_STRESS=1` and checks the initial panel presentation and two
reopenings with 10,000 summaries. Each visit must expose 50 results and give the
search field its internal text responder. The two-second readiness timeout is a
liveness guard. The build does not apply a percentile latency budget to
shared-runner samples.

On an otherwise idle Mac with an unlocked desktop, run:

```sh
mise exec -- scripts/build_benchmarks.sh panel
```

This explicitly runs an optimized Release test after 10 warmup visits and records
100 samples. Each sample covers window presentation, waiting for the first page,
and laying out that page. The test yields through the main run loop between
visits. It does not measure a physical hotkey, actual keyboard input or display
scanout, and is not a release interaction sign-off.

A desktop focus probe must pass before and after sampling. An unavailable
desktop fails the run without writing samples.

Each invocation saves `samples.json` (raw show, layout and ready times in
milliseconds), `test.log` (p50/p95), `toolchain.log` (Swift, Xcode, macOS and
hardware class), and `source.json` (revision, dirty state and source fingerprint)
under `.artifacts/benchmarks/panel/run.*/`. A failed test, missing samples or source
change invalidates the run. Ordinary preflight excludes `testBenchmark…` cases.

Compare base and head on the same machine with the same toolchain, data and
display/session conditions. Alternate their run order and retain every run to
establish normal variation before choosing a regression budget. The former
150 ms Debug assertion is not a calibrated Release or shared-runner budget.

## CI and interpretation

`CI - Performance` runs on `main`, relevant PRs and manual dispatch.
`CI - Tests` separately validates the macOS Record workloads. Preview simulation
runs directly on Ubuntu 24.04 with Swift 6.2.1 and a commit-pinned setup action.
The native runner supports the simulator's `setarch` call. Actions are pinned to
commits; this public repository uses tokenless uploads and `contents: read`.

[CPU simulation](https://codspeed.io/docs/instruments/cpu) reduces sensitivity to
host load, but excludes system-call time. It measures the CPU cost of Linux
Swift/Foundation text processing, not Apple Silicon latency. The new instrument
needs a successful `main` baseline; old macOS walltime results are not comparable.

Actual SQLite I/O latency needs a separate experiment on a fixed, otherwise idle
Mac or a suitable dedicated runner. The experiment must fix data, toolchain and
cache conditions, compare both revisions on the same machine in interleaved
order, and establish the noise floor before drawing a conclusion. Shared-runner
walltime and CPU simulation cannot establish that latency. No new I/O measurement
tool is introduced here.

The buffer fixture uses a fixed synthetic key and temporary files. It does not
measure Keychain authorization, physical copy/paste or application compatibility;
those require the separate macOS and Record acceptance checks.

References: [Spark's benchmark layout](https://github.com/zendev-lab/spark/tree/main/benchmarks)
and [CodSpeed's custom harness guide](https://github.com/CodSpeedHQ/instrument-hooks/blob/main/CUSTOM_HARNESS.md).
