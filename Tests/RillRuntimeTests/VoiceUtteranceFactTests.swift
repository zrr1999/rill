import AppKit
import XCTest

@testable import RillCore
@testable import RillPersistence
@testable import RillPlatform
@testable import RillProviders
@testable import RillRecords
@testable import RillWorkflows

final class VoiceUtteranceFactTests: XCTestCase {
  func testVoiceFactIsOnDiskBeforeCatalogCommitAndRecoversOnce() async throws {
    let fixture = try makeFixture()
    let runID = UUID()
    let audio = Data([9, 8, 7, 6, 5, 4])
    let audioURL = fixture.directory.appendingPathComponent("utterance.wav")
    try audio.write(to: audioURL, options: .withoutOverwriting)
    let capture = VoiceUtteranceCapture(
      recognitionText: "识别结果",
      audio: try CapturedAudio(
        durationSeconds: 0.4,
        format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16),
        fileURL: audioURL
      )
    )
    let spoken = voiceDraft(runID: runID, text: "落地这一次")
    let cutoff = CatalogCommitCutoff(base: fixture.store)
    let killed = RecordStore(persistence: cutoff)

    do {
      _ = try await killed.ingest(
        spoken, into: [RecordCollection.voiceInputID], voiceCapture: capture)
      XCTFail("The catalog transaction must not commit")
    } catch let error as RecordStoreError {
      XCTAssertEqual(error, .persistenceUnavailable)
    }

    let visibleBeforeCatalogCommit = await cutoff.factVisibleBeforeCatalogCommit
    XCTAssertEqual(visibleBeforeCatalogCommit?.audio, audio)
    XCTAssertEqual(visibleBeforeCatalogCommit?.recognitionText, "识别结果")
    XCTAssertEqual(visibleBeforeCatalogCommit?.payloadText, "落地这一次")
    XCTAssertEqual(visibleBeforeCatalogCommit?.runID, runID)

    let witness = try reopen(fixture)
    let fact = try await witness.loadVoiceUtteranceFact(runID: runID)
    XCTAssertEqual(fact?.audio, audio)
    XCTAssertEqual(fact?.recognitionText, "识别结果")
    XCTAssertEqual(fact?.payloadText, "落地这一次")
    let catalogBeforeRecovery = try await witness.loadRecordCatalog()
    XCTAssertNil(catalogBeforeRecovery)

    let recoveryEvents = RecordCollectionEventProbe()
    let recovered = RecordStore(persistence: witness, collectionEventSink: recoveryEvents)
    let first = try await spokenRecord(in: recovered, text: "落地这一次", runID: runID)
    let events = await recoveryEvents.events()
    XCTAssertTrue(events.isEmpty)
    let restarted = RecordStore(persistence: try reopen(fixture))
    let second = try await spokenRecord(in: restarted, text: "落地这一次", runID: runID)
    XCTAssertEqual(first.record.id, second.record.id)
    let recoveredCount = try await restarted.catalogSnapshot().records.count
    XCTAssertEqual(recoveredCount, 1)
    let reopenedFact = try await restarted.voiceUtteranceFact(runID: runID)
    XCTAssertEqual(reopenedFact?.audio, audio)
    XCTAssertEqual(reopenedFact?.recognitionText, "识别结果")

    _ = try await restarted.ingest(
      spoken, into: [RecordCollection.voiceInputID], voiceCapture: capture)
    let replayedCount = try await restarted.catalogSnapshot().records.count
    XCTAssertEqual(replayedCount, 1)
    let replayed = try await restarted.record(id: first.record.id)
    XCTAssertEqual(replayed?.record.payload, .text("落地这一次"))

    var rewritten = spoken
    rewritten.payload = .text("另一句")
    do {
      _ = try await restarted.ingest(
        rewritten, into: [RecordCollection.voiceInputID], voiceCapture: capture)
      XCTFail("A stored utterance cannot change its text")
    } catch let error as RecordStoreError {
      XCTAssertEqual(error, .persistenceUnavailable)
    }
    let unchanged = try await restarted.record(id: first.record.id)
    XCTAssertEqual(unchanged?.record.payload, .text("落地这一次"))
    let unchangedFact = try await restarted.voiceUtteranceFact(runID: runID)
    XCTAssertEqual(unchangedFact?.audio, audio)
    XCTAssertEqual(unchangedFact?.payloadText, "落地这一次")

    let membership = try XCTUnwrap(second.memberships.first)
    let derived = try await restarted.replace(
      membershipID: membership.id,
      expectedRevision: membership.revision,
      with: .text("改写")
    )
    XCTAssertNotEqual(derived.record.id, first.record.id)
    XCTAssertEqual(derived.record.payload, .text("改写"))
    let original = try await restarted.record(id: first.record.id)
    XCTAssertEqual(original?.record.payload, .text("落地这一次"))
  }

  func testDeletingDeduplicatedRecordAlsoDeletesEveryUtteranceAfterRestart() async throws {
    let fixture = try makeFixture()
    let store = RecordStore(persistence: fixture.store)
    let original = try await store.ingest(
      RecordDraft(payload: .text("same"), provenance: RecordProvenance(source: .init(kind: .systemClipboard))),
      into: [RecordCollection.inboxID])
    let runs = [UUID(), UUID()]
    for (index, runID) in runs.enumerated() {
      let bytes = Data([UInt8(index)])
      let capture = VoiceUtteranceCapture(
        recognitionText: "same",
        audio: try CapturedAudio(
          durationSeconds: 0.1, format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16),
          inlineData: bytes))
      let projection = try await store.ingest(
        voiceDraft(runID: runID, text: "same"), into: [RecordCollection.inboxID], voiceCapture: capture)
      XCTAssertEqual(projection.id, original.id)
      let stored = try await store.voiceUtteranceFact(runID: runID)
      XCTAssertEqual(stored?.audio, bytes)
    }
    let pending = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertTrue(pending.isEmpty)
    try await store.deleteRecord(original.id)

    let restarted = RecordStore(persistence: try reopen(fixture))
    let catalog = try await restarted.catalogSnapshot()
    XCTAssertTrue(catalog.records.isEmpty)
    for runID in runs {
      let stored = try await restarted.voiceUtteranceFact(runID: runID)
      XCTAssertNil(stored)
    }
  }

  func testOversizedFileIsRejectedBeforeStagingTheUtterance() async throws {
    let fixture = try makeFixture()
    let url = fixture.directory.appendingPathComponent("too-large.wav")
    try Data().write(to: url)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: UInt64(VoiceUtteranceFact.maximumAudioByteCount) + 1)
    try file.close()
    let audio = try CapturedAudio(
      durationSeconds: 1, format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16),
      fileURL: url)
    let store = RecordStore(persistence: fixture.store)
    do {
      _ = try await store.ingest(
        voiceDraft(runID: UUID(), text: "oversized"), into: [],
        voiceCapture: VoiceUtteranceCapture(recognitionText: "oversized", audio: audio))
      XCTFail("An oversized recording was admitted")
    } catch let error as RecordStoreError {
      XCTAssertEqual(error, .payloadLimitReached)
    }
    let pending = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertTrue(pending.isEmpty)
  }

  func testPermissionDeniedInsertionKeepsTheSpokenUtterance() async throws {
    try await assertFailedInsertionKeepsUtterance(accessibilityGranted: false, activateFocus: true)
  }

  func testFocusLossInsertionKeepsTheSpokenUtterance() async throws {
    try await assertFailedInsertionKeepsUtterance(accessibilityGranted: true, activateFocus: false)
  }

  private func assertFailedInsertionKeepsUtterance(
    accessibilityGranted: Bool,
    activateFocus: Bool
  ) async throws {
    let fixture = try makeFixture()
    let runID = UUID()
    let workflow = voiceWorkflow()
    let source = UtterancePCMSource()
    let runtime = LocalSpeechVoiceCaptureRuntime(permissionRequester: { true }, sourceFactory: { source })
    let request = AudioCaptureRequest(runID: runID, workflow: workflow)
    try await runtime.startCapture(request: request)
    source.frames.continuation.yield(Array(repeating: -0.25, count: 800))
    let capture = try await runtime.finishCaptureDeferred(for: request).value()
    defer { _ = try? capture.removeManagedTemporaryFile() }
    XCTAssertEqual(capture.durationSeconds, 2_400.0 / 16_000, accuracy: 0.0001)
    let audio = try Data(contentsOf: XCTUnwrap(capture.fileURL))
    let store = RecordStore(persistence: fixture.store)
    let focus = FocusSnapshot(
      applicationName: "Editor",
      bundleIdentifier: "com.example.Editor",
      processIdentifier: 42,
      focusedRole: "AXTextArea",
      selectedText: "",
      secureInput: false
    )
    let context = ContextSnapshot(
      focus: focus,
      clipboard: SystemClipboardSnapshot(plainText: "", changeCount: 0)
    )
    let recognition = RecognitionResult(rawText: "已说的话", bestText: "已说的话")
    let references = [
      OutputActionReference(
        id: RecordActionID.store,
        configuration: WorkflowOutputParameters(collections: [RecordCollection.voiceInputID.rawValue])
      ),
      OutputActionReference(id: RecordActionID.focusedApplicationInsert),
    ]
    let plan = WorkflowPlan(
      setup: WorkflowSetupPhase(speechRoute: WorkflowSpeechRoute(recognizerID: "test.recognizer")),
      process: WorkflowProcessPhase(steps: [WorkflowProcessStep(kind: .recognizeSpeech)]),
      output: WorkflowOutputPhase(actions: references)
    )
    let resolved = ResolvedWorkflowPlan(
      outputConfigurations: try references.map(WorkflowActionConfiguration.init),
      steps: [],
      declaration: plan,
      recognizerID: "test.recognizer",
      recognitionHints: .empty,
      replacementRules: [],
      activeVocabularyCollectionCount: 0,
      validHotwordCount: 0,
      omittedHotwordCount: 0,
      rejectedHotwordCount: 0,
      recognizerAcceptsHotwords: false
    )
    let session = WorkflowRunSession(
      runID: runID,
      workflow: workflow,
      trigger: .hotkey,
      contextSnapshot: context,
      recognitionOptions: SpeechRecognitionRequestOptions(),
      resolvedPlan: resolved,
      startedAt: Date(timeIntervalSince1970: 20),
      receiptIsActive: false
    )
    let pasteboard = await MainActor.run { SystemClipboardPort() }
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { accessibilityGranted },
      focusController: TextInjectionEngine.FocusController(
        currentIdentity: {
          TextInjectionEngine.FocusIdentity(bundleIdentifier: "com.other.App", processIdentifier: 7)
        },
        activate: { _ in activateFocus }
      )
    )
    let executor = WorkflowOutputExecutor(
      actionRegistry: OutputActionRegistry(actions: [
        RecordStoreAction(ingestion: RecordIngestionCoordinator(store: store)),
        FocusedApplicationInsertAction(engine: engine),
      ]),
      runReceiptRecorder: nil,
      eventBus: EventBus(),
      diagnostics: nil,
      lane: .primary
    )

    do {
      _ = try await executor.deliver(
        finalText: "插入失败仍在",
        recognition: recognition,
        in: session,
        capturedAudio: capture
      )
      XCTFail("Insertion must fail")
    } catch let failure as OutputActionExecutionFailure {
      XCTAssertEqual(failure.successfulActionCount, 1)
      let expected =
        accessibilityGranted
        ? TextInjectionEngine.InjectionError.targetFocusActivationFailed.localizedDescription
        : TextInjectionEngine.InjectionError.accessibilityPermissionRequired.localizedDescription
      XCTAssertEqual(failure.message, expected)
    }

    let kept = try await spokenRecord(in: store, text: "插入失败仍在", runID: runID)
    XCTAssertEqual(kept.record.payload, .text("插入失败仍在"))
    let fact = try await store.voiceUtteranceFact(runID: runID)
    XCTAssertEqual(fact?.audio, audio)
    XCTAssertEqual(fact?.recognitionText, "已说的话")
    XCTAssertEqual(fact?.payloadText, "插入失败仍在")

    XCTAssertTrue(try capture.removeManagedTemporaryFile())
    let reopened = RecordStore(persistence: try reopen(fixture))
    let again = try await spokenRecord(in: reopened, text: "插入失败仍在", runID: runID)
    XCTAssertEqual(again.record.id, kept.record.id)
    XCTAssertEqual(again.record.payload, .text("插入失败仍在"))
    let reopenedFact = try await reopened.voiceUtteranceFact(runID: runID)
    XCTAssertEqual(reopenedFact?.audio, audio)
    let reopenedCount = try await reopened.catalogSnapshot().records.count
    XCTAssertEqual(reopenedCount, 1)
  }

  private func spokenRecord(
    in store: RecordStore, text: String, runID: UUID
  ) async throws -> RecordProjection {
    let snapshot = try await store.catalogSnapshot()
    let match = try XCTUnwrap(
      snapshot.records.first { $0.header.provenance.workflowRunID == runID })
    let loaded = try await store.record(id: match.id)
    let projection = try XCTUnwrap(loaded)
    XCTAssertEqual(projection.record.payload, .text(text))
    XCTAssertEqual(projection.record.provenance.workflowRunID, runID)
    return projection
  }

  private func voiceDraft(runID: UUID, text: String) -> RecordDraft {
    RecordDraft(
      payload: .text(text),
      provenance: RecordProvenance(
        source: RecordSourceIdentity(kind: .workflow),
        workflowID: UUID(uuidString: "B9E19A88-F9FB-4AB3-8444-CDBF7E215A88"),
        workflowRunID: runID
      ),
      createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
  }

  private func voiceWorkflow() -> WorkflowDefinition {
    WorkflowDefinition(
      name: "Speech Recognition",
      plan: WorkflowPlan(
        setup: WorkflowSetupPhase(speechRoute: WorkflowSpeechRoute(recognizerID: "test.recognizer")),
        process: WorkflowProcessPhase(steps: [WorkflowProcessStep(kind: .recognizeSpeech)]),
        output: WorkflowOutputPhase(actions: [
          OutputActionReference(id: RecordActionID.store),
          OutputActionReference(id: RecordActionID.focusedApplicationInsert),
        ])
      ),
      ui: WorkflowUIConfig(symbolName: "mic.fill", accentColorName: "red")
    )
  }

  private struct Fixture {
    let directory: URL
    let databaseURL: URL
    let protector: AESGCMDataProtector
    let store: SQLitePersistenceStore
  }

  private func makeFixture() throws -> Fixture {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("rill-voice-fact-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appendingPathComponent("records.sqlite")
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x5A, count: AESGCMDataProtector.keyByteCount))
    return Fixture(
      directory: directory,
      databaseURL: databaseURL,
      protector: protector,
      store: try SQLitePersistenceStore(databaseURL: databaseURL, localDataProtector: protector)
    )
  }

  private func reopen(_ fixture: Fixture) throws -> SQLitePersistenceStore {
    try SQLitePersistenceStore(databaseURL: fixture.databaseURL, localDataProtector: fixture.protector)
  }
}

private final class UtterancePCMSource: LocalSpeechAudioCaptureSource {
  let frames = AsyncThrowingStream<[Float], Error>.makeStream()
  let meterRMS: [Float] = [0.2]

  func startStreaming() -> LocalSpeechAudioStream {
    frames.continuation.yield(Array(repeating: 0.2, count: 1_600))
    return LocalSpeechAudioStream(
      stream: frames.stream, continuation: frames.continuation,
      terminalState: AppleVoiceProcessingPCMStreamTerminalState())
  }

  func stop() { frames.continuation.finish() }
}

private actor CatalogCommitCutoff: RecordCatalogPersistenceStore {
  private let base: SQLitePersistenceStore
  private(set) var factVisibleBeforeCatalogCommit: VoiceUtteranceFact?

  init(base: SQLitePersistenceStore) {
    self.base = base
  }

  func loadRecordCatalog() async throws -> RecordCatalogRead? {
    try await base.loadRecordCatalog()
  }

  func loadRecordPayload(_ reference: RecordGraphPersistenceBlobReference) async throws -> Data {
    try await base.loadRecordPayload(reference)
  }

  func commitRecordCatalog(_ mutation: RecordCatalogMutation) async throws -> Int64 {
    _ = mutation
    if let runID = try await base.pendingVoiceUtteranceRunIDs().first {
      factVisibleBeforeCatalogCommit = try await base.loadVoiceUtteranceFact(runID: runID)
    }
    throw RecordStoreError.persistenceUnavailable
  }

  func commitVoiceUtteranceFact(_ fact: VoiceUtteranceFact) async throws {
    try await base.commitVoiceUtteranceFact(fact)
  }

  func loadVoiceUtteranceFact(runID: UUID) async throws -> VoiceUtteranceFact? {
    try await base.loadVoiceUtteranceFact(runID: runID)
  }

  func pendingVoiceUtteranceRunIDs() async throws -> [UUID] {
    try await base.pendingVoiceUtteranceRunIDs()
  }

  func loadRecordGraph() async throws -> RecordGraphPersistenceReadSnapshot {
    try await base.loadRecordGraph()
  }

  func replaceRecordGraph(with snapshot: RecordGraphPersistenceWriteSnapshot) async throws -> Int64 {
    try await base.replaceRecordGraph(with: snapshot)
  }
}
