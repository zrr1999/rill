# Architecture

Rill separates domain contracts, runtime decisions, external effects, and UI state. [Package.swift](../Package.swift) defines the module graph; [AppBootstrap](../Sources/RillApp/AppBootstrap.swift) assembles the concrete implementations.

## Where to start

Runtime relationships can cross injected ports without a module import:
`RecordStore` uses Core persistence ports that AppBootstrap connects to SQLite.

For common changes, follow these entry points and then the owning contract:

- **Local dictation:** [SessionCoordinator](../Sources/RillWorkflows/SessionCoordinator.swift)
  owns admission and the frozen run. Speech uses the separate
  [worker](../Sources/RillSpeechWorker/Main.swift); ordered outputs belong to
  [WorkflowOutputExecutor](../Sources/RillWorkflows/WorkflowOutputExecutor.swift).
  See [workflow execution](workflow-toml.md) for authorization and output semantics.
- **Clipboard reuse:** [SystemClipboardCaptureController](../Sources/RillClipboard/SystemClipboardCaptureController.swift)
  admits capture, [RecordStore](../Sources/RillRecords/RecordStore.swift) owns the
  committed graph, and [RecordInteractionController](../Sources/RillRecords/RecordInteractionController.swift)
  serializes explicit delivery. See [Record architecture](record-architecture.md).
- **Optional text processing:** [WorkflowTextExecutor](../Sources/RillWorkflows/WorkflowTextExecutor.swift)
  executes authorized steps; [WorkflowRunReceiptRecorder](../Sources/RillWorkflows/WorkflowRunReceiptRecorder.swift)
  commits terminal history and receipts together. See the state ownership and
  workflow sections below before changing cancellation or recovery.
- **Independent input method:** [RillInputMethodMain](../Sources/RillInputMethod/RillInputMethodMain.swift)
  starts the input source; [RillInputController](../Sources/RillInputMethodKit/RillInputController.swift)
  owns composition and commits through InputMethodKit. See
  [input method development](input-method-development.md) for process boundaries
  and native acceptance.

Validation commands live in [CONTRIBUTING.md](../CONTRIBUTING.md#验证); native
acceptance requirements are in the [release QA checklist](release-qa-checklist.md).

## Runtime data flow

Build-time imports (next section) and runtime data flow are different. AppBootstrap
can wire ports across modules that do not import each other. A runtime
`RecordStore → SQLite` edge does not imply a `RillRecords → RillPersistence`
import.

```mermaid
flowchart LR
    App[RillApp] -->|inject services and builtin workflows| UI[RillUI]
    UI -->|start authorized runs and output choices| WF[RillWorkflows]
    Platform[RillPlatform] -->|admitted live audio| WF
    Knowledge[RillKnowledge] -->|vocabulary and hotword context| WF
    WF -->|final recognition| Speech[RillSpeech]
    Speech -->|supervised worker IPC| Worker[RillSpeechWorker]
    Worker -->|local inference| MLX[RillMLXRuntime]
    WF -->|frozen service config| Providers[RillProviders]
    WF -->|save final text| Records[RillRecords]
    Clipboard[RillClipboard] -->|stable authorized capture| Records
    Records -->|Core persistence ports| Persistence[RillPersistence]
    Records -->|explicit delivery| Platform
    UI -->|settings and control| IPC[RillInputMethodIPC]
    IPC -->|local control messages| IMK[RillInputMethodKit]
    IME[RillInputMethod] -->|run input source| IMK
    IMK -->|keys and commits| Rime[CRime]
```

Evidence for each edge lives in the source linked from the paths below; the usual
assembly root is [AppBootstrap.swift](../Sources/RillApp/AppBootstrap.swift).

A temporary Keychain error at launch postpones construction of the app container. The waiting window and menu are independent of storage. Unlock, wake and activation events request another open, with a timer covering missed events. Only a successful key check and normal storage validation can open saved data. No capture or editing starts while waiting. Other storage failures still open an explicitly session-only workspace.

## End-to-end paths

These four paths are the former code-map flows, kept as navigation and review
checklists. Native acceptance still needs an unlocked macOS session; see the
[release QA checklist](release-qa-checklist.md).

### Local dictation

Native check: prepare a local ASR model, enable target-app output on the current
Fn workflow, hold Fn, speak non-sensitive text, then confirm the saved record and
the target app.

1. [AuthorizedLiveAudioSession](../Sources/RillWorkflows/AuthorizedLiveAudioSession.swift)
   admits microphone and hotkey capture after authorization (`RillPlatform` → `RillWorkflows`).
2. [SessionCoordinator](../Sources/RillWorkflows/SessionCoordinator.swift) and
   [WorkflowPlanCompiler](../Sources/RillWorkflows/WorkflowPlanCompiler.swift)
   freeze the authorized workflow and compile recognition plus selected outputs.
3. [MLXAudioSwiftWorkerRecognizer](../Sources/RillSpeech/MLXAudioSwiftWorkerRecognizer.swift)
   sends audio to the supervised helper (`RillWorkflows` → `RillSpeech` →
   `RillSpeechWorker` → `RillMLXRuntime`).
4. [WorkflowOutputExecutor](../Sources/RillWorkflows/WorkflowOutputExecutor.swift)
   runs enabled outputs in declaration order; builtin dictation saves first, then
   optional insert / staging
   ([speechRecognition.toml](../Sources/RillPlatform/Resources/BuiltinWorkflows/speechRecognition.toml)).
5. [RecordStore](../Sources/RillRecords/RecordStore.swift) commits the Record
   through persistence ports, then publishes.
6. AppBootstrap-supplied platform output inserts into an authorized target; on
   failure the saved record remains.

Dictation start, submit, and focused insertion also append a content-free line to
`~/Library/Application Support/LocalTimeline/events.jsonl`.
Only the daily app (`dev.zrr.Rill`) shares this file. AppBootstrap leaves the
writer unset for launch smoke tests, development builds, and unbundled runs.
It injects one [timeline writer](../Sources/RillCore/LocalTimeline.swift)
into capture and focused insertion for the daily app. Both use the [dictation rule](../Sources/RillCore/DictationTimeline.swift)
on the workflow frozen for the run. Tests and other callers that supply no
writer leave the shared file untouched. The writer queues each append after
capture has started, after the stop task is scheduled, and after insertion has
returned, so the write is not on the capture or paste path. The file stays on
this Mac: no network connection, no transcript, and no audio. It keeps at most
1 MiB. When the file exceeds that limit, it drops the oldest whole lines to
leave at least 16 KiB free for new events. Another process reads the same file
and orders lines by `t`. Readers lock the file during the snapshot and skip malformed
lines or lines over 511 bytes excluding the newline. Record commit is unchanged.

### Application launcher

[LauncherModel](../Sources/RillUI/LauncherModel.swift) owns the query, selection and session-only ordering. Refreshes follow the best match until the user moves the selection or opens its actions. That choice then follows the target across reordering. Dismissal cancels directory refresh and search. Records and the launcher share text folding, pinyin and word matching in [SearchText](../Sources/RillCore/SearchText.swift). Each owns its own results and ranking.

[RecordPanelController](../Sources/RillApp/RecordPanelController.swift) presents one page at a time. A draft command retains the window until it finishes. A launcher visit skips record loading and target capture. An explicit selection dispatches a typed command only after dismissal, with no paste or foreground restoration. [ApplicationLauncher](../Sources/RillPlatform/ApplicationLauncher.swift) discovers bundles and opens the selected URL via macOS. AppBootstrap injects those operations and the optional system shortcut. These actions do not start workflow runs or produce records.

Each built-in [ProjectProvider](../Sources/RillCore/ProjectProvider.swift) declares its opt-in setting, bundle ID, history format and supported destinations. The same destination check governs the action list and dispatch. Cursor and VS Code share an adapter. Codex accepts only a local folder for a new thread. Providers are compiled into Rill, not loaded from external code.

[EditorProjectHistory](../Sources/RillPersistence/EditorProjectHistory.swift) uses separate read-only GRDB connections. It reads Code's recent entries or the ordered `projects` and `project_roots` in `~/.codex/state_5.sqlite`. Missing or incompatible Codex storage affects only that source. There is no fallback to thread history. [RecentProject](../Sources/RillCore/RecentProject.swift) validates location and kind without contacting a host or touching project files. Each history publishes independently. A project keeps its identity across changes of editor or source. [LauncherTarget](../Sources/RillCore/LauncherApplication.swift) keeps the originating editors separate from the editor selected for opening. The launcher checks both the available sources and the chosen editor before dispatch and before remembering a successful open. An action list keeps its commands stable until dismissed.

### Clipboard reuse

Native check: enable capture, copy non-sensitive text, find it under All Records,
then explicitly deliver it into a test field.

1. [SystemClipboardCaptureController](../Sources/RillClipboard/SystemClipboardCaptureController.swift)
   observes change counts and admits a stable, authorized snapshot.
2. [RecordStore](../Sources/RillRecords/RecordStore.swift) ingests, deduplicates,
   and updates memberships; [SQLitePersistenceStore](../Sources/RillPersistence/SQLitePersistenceStore.swift)
   commits the graph.
3. UI surfaces the record; [RecordInteractionController](../Sources/RillRecords/RecordInteractionController.swift)
   serializes explicit delivery through the injected platform output port.

### Optional text processing (Smart Cleanup)

Native check: with an authorized global LLM service, enable the Smart Cleanup Fn
workflow, dictate test text, then inspect the saved result and run receipt.

1. UI configures the model service and enables
   [smartCleanup.toml](../Sources/RillPlatform/Resources/BuiltinWorkflows/smartCleanup.toml)
   with optional outputs
   ([AppModel+WorkflowActions](../Sources/RillUI/AppModel+WorkflowActions.swift)).
2. [WorkflowTextExecutor](../Sources/RillWorkflows/WorkflowTextExecutor.swift)
   and [PrivacyRunGate](../Sources/RillWorkflows/PrivacyRunGate.swift) validate
   capability and authorization against a frozen model snapshot.
3. Provider adapters such as
   [OpenAITextRewriteTransformer](../Sources/RillProviders/OpenAITextRewriteTransformer.swift)
   perform the remote call (`RillWorkflows` → `RillProviders`).
4. [WorkflowRunReceiptRecorder](../Sources/RillWorkflows/WorkflowRunReceiptRecorder.swift)
   commits terminal run body and receipt in one generation via persistence.

### Independent input method

Native check: select the installed Rill input source, type pinyin and choose a
candidate while the main app is quit; confirm committed text.

1. [RillInputMethodMain](../Sources/RillInputMethod/RillInputMethodMain.swift)
   starts the input-source process.
2. [RillInputController](../Sources/RillInputMethodKit/RillInputController.swift)
   owns composition; [CRime](../Sources/CRime/RillRime.c) handles keys through
   librime; commits go to the InputMethodKit client.
3. Optional host control uses
   [LocalInputMethodChannel](../Sources/RillInputMethodIPC/LocalInputMethodChannel.swift)
   (`RillUI` → `RillInputMethodIPC` → `RillInputMethodKit`). Process boundaries
   and install acceptance:
   [input method development](input-method-development.md).

## Module dependencies

Arrows point from a consumer to its build-time dependencies (`Package.swift`).
Runtime wiring across ports is in [Runtime data flow](#runtime-data-flow) above.

```mermaid
flowchart TD
    App[RillApp] --> UI[RillUI]
    App --> Workflows[RillWorkflows]
    App --> Clipboard[RillClipboard]
    App --> Persistence[RillPersistence]
    App --> Providers[RillProviders]
    Workflows --> Records[RillRecords]
    Workflows --> Knowledge[RillKnowledge]
    Clipboard --> Records
    Clipboard --> Platform[RillPlatform]
    Providers --> Speech
    UI --> Workflows
    UI --> Knowledge
    UI --> Records
    UI --> Contract[RillInputMethodContracts]
    UI --> IPC[RillInputMethodIPC]
    IPC --> Contract
    IME[RillInputMethod] --> IMK[RillInputMethodKit]
    IMK --> Contract
    IMK --> IPC
    IMK --> Rime[CRime / pinned librime]
    Worker[RillSpeechWorker] --> MLX[RillMLXRuntime]
    Worker --> SpeechContracts[RillSpeechContracts]
    MLX --> SpeechContracts
    Speech --> SpeechContracts
    SpeechContracts --> Core
    Records --> Core[RillCore]
    Knowledge --> Core
    Workflows --> Core
    Speech --> Core
    Persistence --> Core
    Platform --> Core
```

| Module | Responsibility |
| --- | --- |
| Core | Shared values, privacy contracts, and ports. No feature implementation dependencies. |
| Speech | ASR/TTS and worker client. Microphone capture and voice input hub live in Platform. Speech requests carry a frozen configuration and resolved hints, not a workflow definition. Model catalogs and worker protocols stay in SpeechContracts. |
| Clipboard | Passive system clipboard observation, collection controls and capture adapter. Ordinary copy/paste remains native. |
| Records | Record graph, collection/search/retention operations, ingestion and delivery interaction. `RecordStore` remains the sole graph owner. |
| Knowledge | Vocabulary suggestions and context memory preparation/maintenance. Their authorization and scopes stay separate. |
| Workflows | Trigger/session orchestration, selected-text input, workflow execution, cancellation and receipts. It connects Record reuse to workflow execution. |
| InputMethod / InputMethodKit | Independent InputMethodKit process, Rime sessions and nonactivating AppKit candidates. No application, speech, workflow or database dependency. |
| InputMethodContracts | Versioned messages and installation paths shared by the two processes. |
| InputMethodIPC | Nonblocking local stream transport, framing and mutual process identity checks using the macOS Security adapter. |
| Platform / Providers / Persistence | macOS adapters, text/output providers, and the single SQLite connection/transaction owner. |
| UI / App | Observable feature models and views; composition, lifecycle and navigation. |
| SpeechContracts / MLXRuntime / SpeechWorker | Lightweight worker contracts and local model execution in a separate process; the worker does not import Speech or host providers. |

`VoiceRunModel`, `WorkflowLibraryModel`, `VocabularyLibraryModel`, `RunHistoryModel`, `SettingsPersistenceModel` and `InputMethodFeatureModel` own observable feature state. Views read those owners directly; compatibility state facades have been removed. `AppModel` still connects application events, settings commands and lifecycle effects across features. The composition root supplies production dependencies explicitly; test factories belong to test-only targets.

History views read terminal bodies and ordered processing steps from run history records. Diagnostic views consume diagnostic events, while each feature owns its current errors and retry state. Runtime notifications connect these consumers; receipts and action results remain the evidence for completed work.

Receipt reloads have their own generation-guarded loading/error state and a visible retry action; a failed read is never presented as a complete empty action list. Retired workflow settings are detected and can be exported as raw data but are never decoded into executable workflows. Invalid stored failed-audio recovery settings remain disabled with an explicit warning. Correction-rule dialogs wait for the tracked settings write and expose retry/success before reporting a durable save. Workflow explanations remain the authoritative read-only preview for execution readiness and privacy conditions; the library only shows declared route metadata and grounded output-toggle availability.

System effects enter through ports or closures. For example, `RecordingSessionManager` and `WorkflowAudioRunController` own the validity of their `RecordingCueToken` values, while App supplies the shared sound and haptic effect. Validation and playback scheduling share one synchronous boundary after the MainActor hop. Clipboard capture receives only a Record ingestion port. `RecordInteractionController` owns delivery serialization and its shutdown drain separately from the clipboard polling lifecycle.

## State and lifetime ownership

| State | Owner | Boundary |
| --- | --- | --- |
| Records, memberships, buffers, routes, leases, and persistence revision | `RecordStore` | Commands commit before publishing catalog updates or collection events. |
| Pending draft text, revisions and speech suggestions | `RecordStore` | Drafts belong to exact buffer entries; sending derives an immutable Record and replaces that entry atomically. |
| Unified panel mode, visibility, placement, target capture and focus | `RecordPanelController` | One controller owns the on-demand page, keeping Collections and Drafts mounted. Cmd+Cmd restores the last mode; dismissal leaves no resident window. Each explicit editing visit freezes its target, and draft sending dismisses the page before output. |
| Draft selection, native composition and unsaved edits | `RecordBufferDraftModel` | One editing session retains local text on failure and drains accepted saves at shutdown; panel visibility does not own persistence. |
| SQLite connection and transactions | `SQLitePersistenceStore` | One GRDB `DatabaseQueue` serves settings, history, and catalog operations. Each synchronous `SQLitePersistenceSession` borrows that connection only for the queue access; a transaction never suspends between statements. |
| Active workflow recording and its cleanup | `RecordingSessionManager` | Cancellation invalidates cue tokens and retains pending work until it settles. |
| Authorized workflow run | `SessionCoordinator` | Frozen workflow/context and resolved provider plan remain attached to one run. |
| Live recognition context | `LiveRecognitionContextResolver` | Compiles vocabulary once at capture admission; the processing lease carries the frozen plan, language, model and hints to final recognition. Complete applicable hotwords remain a separate projection for opt-in Smart Cleanup references. |
| Optional hotword ranking | `HotwordSelection` in Workflows | Owns independent session consent, the bounded memory cache and background tasks. It validates the shared classification credential before and after requests; App shutdown drains accepted work. |
| UI settings reads | `AppModelSettingsReadTaskOwner` | Replaced reads remain owned until drained; shutdown rejects new reads. |
| UI persistence tasks | `PersistenceWriteCoordinator` | Overlapping single-key and atomic multi-key writes serialize; all accepted tasks remain tracked until completion. |
| Unsaved settings and retry policy | `SettingsPersistenceModel` | Latest-write completion updates visible state; failures retain the exact value to retry. `AppSettingsCodec` owns stored-value decoding and migration. |
| Voice presentation | `VoiceRunModel` | Progress is accepted only from the currently presented run and lane. |
| History browsing | `RunHistoryModel` | Read sessions, page locators, deep links, and privacy-scoped queries have one owner. |
| Vocabulary | `VocabularyLibraryModel` | Collection mutations and legacy-rule projection update the runtime source together; persisted default bindings retain their scope and uses. |
| Terminal run body and receipt | `WorkflowRunReceiptRecorder` | Runtime freezes both values and commits them in one generation and one transaction; UI only reloads or displays an explicit session-only result. |
| Timed-out external work | `BoundedOperation` | A cancelled caller does not free the resource slot until the underlying operation returns. Shutdown seals and drains accepted work. |
| Workflow files and enabled state | `XDGWorkflowFileStore` and `WorkflowLibraryModel` | External editors own text editing. The library applies initial, recovered and reloaded file results through one update; reloads retain invalid definitions for diagnosis while blocking new runs. File writes check the last loaded source before replacement. |

`AppModel` receives its production services explicitly; `RillTestSupport` supplies only test defaults. Feature models own their observable status and accepted task collections. Settings changes enter explicit commands; assigning a field no longer starts persistence or model work through `didSet`. Business presentation types live beside their feature owner, while `L10n` is the single translation entry point.

`WorkflowRunReporter` publishes content-free, run/lane-scoped stage events even when diagnostics are disabled. The output executor enters saving or delivering at the actual action boundary. UI ignores stages from retired or mismatched runs. Failed action receipts optionally carry proof that no output was applied. Missing proof, cancelled actions, and legacy receipts remain unconfirmed; recovery never automatically repeats an output and exposes existing text first.

Model adapters share `ModelFiles` for downloads, streaming digests and atomic filesystem publication. Pinned inventories and receipt policies remain adapter owned. A per-model process lock guards abandoned staging cleanup and publication; a filesystem swap keeps an existing publication intact until replacement succeeds.

Settings writes and reads have different shutdown contracts. Reads can be cancelled and sealed. Accepted writes must finish, including older writes whose storage implementation ignores cancellation. `PersistenceWriteCoordinator` therefore waits for a replaced write before starting the next value for that key, ignores stale completion results, and drains tasks added during a flush. Unrelated keys can progress independently. Store errors become presentation state in AppModel; the task owner does not know about localization, credentials, or workflow availability.

SQLite repository extensions divide queries by domain while preserving the connection's transaction boundary. Splitting them into independent actors would require a new transaction contract, particularly for history clear barriers and Record migration.

`AuthorizedLiveAudioSession` shares the capture admission boundary between held recording and workflow-controlled recording: it validates the run and audio lifetime, monitors revocation, rechecks immediately before capture, and starts context preparation only after capture begins. Gesture and window state remain with their respective controllers.

`RecordingSessionManager` keeps active hold-to-talk capture open for 500 ms after the matching hotkey is released. A matching re-press cancels that deadline and continues the same run. Its existing 140 ms startup debounce remains separate. Deferred releases retain run identity and participate in cancellation and shutdown draining; cancellation, authorization revocation, explicit stops and duration limits do not wait for the release delay. A run-scoped release event hides the recording surface immediately. `VoiceRunModel` keeps capture state separate from panel visibility, so tail updates cannot reopen the panel and Esc remains armed until capture closes. A matching re-press restores the same capture presentation. The stop cue follows actual capture closure to keep it out of the recorded tail. The start cue completes playback before microphone capture begins, so speaker output cannot enter the recording. Startup authorization precedes the cue; capture failures after it remain failures and do not produce a stop cue. `HotkeyEventTap` answers gesture-state queries from its recognizer: an observed key-up cannot be overridden by stale system flags. System sampling is reserved for recovering an interrupted tap that may have missed a physical transition.

`EventBus` bounds each subscriber buffer and diagnostic tail. Consecutive presentation updates coalesce; lifecycle boundaries apply backpressure. Terminal run, history, and final presentation updates retain admission even when their producer is cancelled. Shutdown drains producers while consumers are alive, then observes the delivery barrier before closing the UI consumer.

The speech model pool owns model loading. UI selection and explicit preparation use the injected trusted catalog; legacy custom model keys are migration inputs, not a second active configuration or automatic preparation path.

## Recognition and presentation boundaries

The authorization entry freezes the model ID, language, vocabulary revision and resolved hints. Capture preview and final recognition use that same snapshot. Execution still checks live authorization and model enablement; changing the selected model during capture never silently redirects the admitted request. `RecognitionRequest` contains run identity, priority, context needed for selection capture, audio and recognition options. Providers no longer receive a workflow or re-resolve its route. Vocabulary collections remain within RillWorkflows; the provider receives only the resolved hints.

Offline and streaming hint capabilities are distinct. Current Qwen streaming reports requested keyterms as unsupported. Final recognition keeps established candidate limits and applies a complete-prompt token budget using the loaded model tokenizer. Omitted terms are counted, never truncated. Tail PCM accepted before capture stops reaches both WAV storage and an active preview session; diagnostics count delivered preview samples and drained tail samples. Preview observations are host timestamps, not proof of screen presentation.

An admitted, unconditional, content-preserving rewrite automatically binds local realtime preview to its active dictation run. Wake-word, subtitle and agent sessions stay independent. Only the offline decoder uses the frozen hints. The worker buffers up to one minute of undecoded audio and looks for quiet intervals confirmed by Silero. Once speech resumes, it retires the current preview, decodes the preceding samples under the same exclusive Qwen lease policy, then starts the next preview with the buffered tail. Capture, the WAV writer and VAD continue throughout.

Only completed offline segments enter a single-use prefix. The worker discards this prefix on the next transcription stream, offline request, model release or after 30 seconds. The final request must match the run, worker generation, model, language, hints and sample format. The worker checks SHA-256 over the decoded mono Float32 prefix of the sealed WAV before decoding the remaining samples. Mismatch, absent state or an unusable tail takes the full-file path. Neither preview hypotheses nor segment audio are persisted by this optimization.

`WorkflowAudioRunController` belongs to RillWorkflows. Its preparing, starting, recording and stopping states keep the corresponding run resources together; finishing work retains its existing independent cleanup ownership. `AppModel` callers access existing feature owners directly rather than through duplicate state forwarding. Remaining settings commands and lifecycle coordination still live in AppModel.

`OutputAction.execute(record:context:)` is the sole required output entry. Text convenience calls convert once to a Record draft. Output action results, including uncertain delivery, keep the existing receipt contract and must never cause an automatic repeat send.

Atomic settings migration, its legacy recovery copy, ordinary edits and retries share `PersistenceWriteCoordinator`. An overlapping edit waits for the whole older transaction; it cannot cancel the transaction's unrelated keys. Failures remain visible and retain current per-key retry values. Shutdown drains accepted migration writes as well as user edits.

`RecordStore` has one graph value type for live state and the committed rollback value. Publication still follows a successful commit. SQLite schema/migration and diagnostic operations are extensions of the same actor and connection. `RecordSearchCursor` binds pagination and query identity to one catalog revision; workspace and quick-panel consumers retain their own result limits, and reject mixed pages.

## Workflow representation

Workflow TOML under the XDG configuration directory is the durable source of truth. `WorkflowDocument` is the parsed value; external text editors own editing. The application manages activation and templates through `WorkflowFileStore`. The codec owns TOML syntax, Core owns plan validation, and `WorkflowPlanCompiler` resolves runtime providers and vocabulary. Validated process steps become an immutable enum-based execution plan, so the interpreter does not repeatedly interpret optional DTO fields. Output configuration is validated and frozen by action position, including repeated action kinds with different destinations. `WorkflowTextExecutor` executes the compiled text steps; `WorkflowOutputExecutor` owns ordered output actions and their receipt settlement. `SessionCoordinator` owns admission and stage transitions, and `WorkflowRunDiagnostics` records execution progress. Manifest checks use the same semantic compiler as execution.

Legacy workflow migration is resumable by workflow ID. Existing TOML files are preserved, missing files are created with an explicit missing-file expectation, and the legacy library remains active until every definition is accounted for. The protected legacy settings retain a recovery copy after successful migration. Partially created files retain their source expectations on reload; deleting or replacing a workflow checks for external edits and saves the accepted old source as a private recovery version.

`WorkflowPlan.acceptingTextInput()` is the shared projection for Record replay, explicit clipboard-text runs, and audio-to-text projection. It removes the root recognition/resolution stages and speech route while preserving step identities, branches, vocabulary, and output policy. It leaves malformed nested speech steps available for validation to reject. Projection produces a new value; existing workflow and run snapshots remain unchanged.

Explicit text runs retain outputs and use the normal authorized execution path. The compiler can validate a text projection while retaining the original declaration for run receipts.

See [Record architecture](record-architecture.md) for graph invariants and [workflow TOML](workflow-toml.md) for the file format.

## Verification

Run `mise run check` for repository hooks, `mise run test` for domain and native tests, and `mise run package:smoke` to validate the Release build and packaged app. `scripts/test.sh` runs domain tests with four workers and native platform, UI, and application tests serially. CI runs testing and packaging in separate macOS jobs. Build modes and cache boundaries are defined in the [development reference](development.md#构建与缓存). `check_module_boundaries.py` checks SwiftPM dependencies and compiler-reported imports for every production and test target, including direct dependency declarations. A declared internal target that no source file imports fails the same check. `uv run --no-build --script scripts/build_driver.py test-domain` selects a reduced graph from the same manifest into a separate cache; it cannot replace the full CI gate. `mise run test` leaves the 10,000-record stress tests and UI render evidence skipped. `mise run test --desktop --evidence` enables desktop checks, record stress and UI render evidence, matching the macOS tests job. See the [development reference](development.md#测试) to collect render evidence or run storage stress tests separately.

Boundary regressions use controllable stores and suspended operations to verify ordering, cancellation, and shutdown behavior. Physical IME/Fn input, haptics, microphone use, paste, and accessibility still require the device checks in the [release QA checklist](release-qa-checklist.md).

System capture, microphone arbitration, PCM file writing, Shortcuts and Markdown file output live in `RillPlatform`. Providers own model/network adapters and pass streaming sessions through the Core preview contract. VAD observations carry speech state and duration; platform code never imports worker frames or MLX chunk constants. The composition root injects the preview session factory.

History, receipt and diagnostic repositories require generation-aware writes. Their maintenance ports are separate, explicit contracts. Local retention only requires those maintenance ports; `DiagnosticsRecorder` requires both when a persistent repository is supplied, so deletion cannot silently bypass storage. Timestamp-only deletion remains at backend compatibility boundaries.

Temporary audio file removal, timeout isolation and retry cleanup are owned by `RillPlatform`. Runtime receives `ManagedTemporaryAudioCleaning` and an explicit isolation/removal operation; it never copies or deletes audio through Core value types. A timed-out recognizer keeps its isolated file until the actual operation returns, then transfers it to the shared cleanup owner. File ownership and path validation remain mandatory. Legacy JSON manifest decoding stays in Core; only the migration adapter reads the file. Runtime test defaults live in `RillDomainTestSupport`, which is excluded from production dependencies.

### 评测、诊断和功能命令

质量评测位于 `Evals/`，真实模型由每周或手动 CE 的 `RillQualityEvaluations` target 执行；性能工作负载位于 `Benchmarks/`，CodSpeed 仅报告 CPU simulation。 `tools/` 内部包的 `rill_dev.evaluation.run_data` 拥有原始回放数据的读取与配对，质量评分、性能比较和显式综合验收分别消费该数据。回放不依赖任何评分器；正常 CI 只验证评测工具和确定性契约。入口与报告见 [质量评测](../Evals/README.md)。源码指纹与 Release 产物验证仍由构建驱动拥有；评测工具通过其只读 JSON 命令读取结果，不导入构建脚本或维护第二份回执校验。

归档源码统一使用 Corpus 命名。现有 `BenchmarkRecordings` 目录、`audio.benchmark-archive-enabled` 设置值、`benchmark_recordings` / `benchmark_recordings_key` 加密上下文、验证标记和 `benchmark-recording.*` 诊断事件值是持久化身份，保留原值；这不是第二套运行时模型。

`DiagnosticEventName` 是诊断生产端的固定事件类型；字符串只在 JSON/SQLite 边界出现，未知持久化事件转换为 invalid sentinel，保留旧格式兼容。敏感内容仍由既有清洗器限制。 `CorpusRecordingArchiveModel` 单独拥有设置写入、元数据选择、授权和导出任务； Platform 的 `CorpusExporter` 负责认证读取、私有暂存和原子发布。历史维护周期任务归 `RunHistoryModel`，时钟显式注入；测试控制 tick 和完成条件。设置可用性、LLM 验证及其代际取消归 `SettingsPersistenceModel`，工作流解释的任务、失效和回执校验归 `WorkflowLibraryModel`；视图直接发出功能命令，不再经过 AppModel 转发。

语音资源准备与查询命令进一步收敛：`VoiceRunModel` 拥有唤醒词和本地 ASR 准备任务、取消与进度发布；模型切换和退出使旧任务失去发布资格。生产组合根完整注入唤醒词、TTS 选择、验证与播放服务，删除没有产品调用方的独立 TTS 下载入口。本地 ASR 准备只保留一个任务身份，取消后的工作仍由既有任务所有者保留；终止退出遵守原有非阻塞策略，不把取消或句柄释放当成底层推理已退出。

词库模型直接接受编辑命令，更新运行时词库并通过统一设置协调器写入。旧规则只在加载/恢复时迁移，展示投影由当前集合计算；不再保存平行规则数组或 revision 转发层。词库加载中、不可用或退出后拒绝所有编辑命令。删除词库涉及工作流绑定，仍由应用入口协调。

工作区、全局搜索与快捷面板使用同一 `RecordSearch` 游标规则。工作区保留每页 100 条、快捷面板保留每页 50 条的策略；工作区只在整轮查询完成后发布匹配集合。查询、筛选和预览选择通过显式命令驱动，批量重置只启动一次查询，不使用 `didSet` 副作用链。

字幕快照、节流与隐藏任务由 `VoiceRunModel` 统一拥有。退出入口同步清空浮层，取消旧计时器，拒绝晚到字幕和队列刷新；取消隐藏不能清除同一运行的新录音状态。隐私值和加载/保存状态归 `SettingsPersistenceModel`，整份快照共用按键写入协调器；未开始的旧快照合并为最新值，已开始的写入先结束。AppModel 仅协调隐私变化对历史、词库上下文和工作流解释的失效。活动保留期限只有 RunHistoryModel 一份状态，更新期限和查询失效在同一个命令中完成。 Record 输出由 `SessionCoordinator` 执行，交付结算和无内容回执由 `RecordStore` 负责；具体约束见 [Record 架构](record-architecture.md)。

Record 复制、剪贴板采集控制和快捷键录制通过必需的 `RecordInteractionServices` 在 AppModel 构造时注入。首次设置快照读取前先发布当前关闭状态与快捷键；恢复后以单调 revision 发布生效值。AppContainer 不再保存同一组转发闭包，App 启动不再补装可静默失效的默认实现。窗口展示回调仍由窗口生命周期安装；测试替身只在测试工厂定义。

隐私保存失败与其他设置共同保留在未保存队列，整组五键重试；退出关闭用户编辑后仍排空并重试已接受快照。只有被新写入取代的结果不发布；当前写入的取消错误仍保留可重试状态。

## Unified services and workflow admission

Settings own four service categories: ASR, Decision, LLM and TTS. One LLM connection retains the previous fast endpoint, model and Keychain credential in place; the former intelligent connection is never read as a fallback. Inaccessible settings or credentials remain visible and block required dependencies. `LanguageModelSettingsSource` publishes accepted edits without rereading persistence for each request. Workflow LLM tasks explicitly declare `none`, `low` or `high`; verified service capabilities determine the native Responses parameter. Task kind owns instructions, timeout and output bounds independently of reasoning.

`PrivacyRunGate` freezes the selected definition, enabled outputs and required service bindings into each authorized run. Capture, queued processing, transforms and speech output use that snapshot. Settings and companion edits affect later runs. Credential revocation, session consent and stricter privacy still take effect at request and effect boundaries. Missing optional processing services produce skipped receipts; missing required services stop admission with a settings prompt. Optional Decision prediction can be absent while the rewrite continues.

All execution definitions use the new `schema_version = 1` TOML layout. Built-in resources, user files, templates and imports share `WorkflowDocumentCodec` and validation; packaging validates the actual resource bundle using the executable's validation entry point. Old TOML and JSON definitions are unsupported. Legacy settings data is retained and diagnosed without constructing executable workflows.

Output switches live in the adjacent `<name>.state.json`. File writes compare both loaded sources, replace atomically and preserve backups. Corrupt, mismatched or stale state blocks new runs. `PersistenceWriteCoordinator` retains accepted state writes until shutdown drains them. Automatic outputs cannot be disabled; optional outputs can all be off. Executors run only the frozen enabled list, in order, preserving partial receipts after committed effects. Pending collection, collection targets, Decision gates and editor dictation are explicit declarations; no built-in identity or global output setting rewrites an execution plan.
