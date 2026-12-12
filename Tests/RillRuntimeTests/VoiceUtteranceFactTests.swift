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

  func testDeletionIncludesAnInterruptedRepeatBeforeRestart() async throws {
    try await checkInterruptedRepeat(deleteRecord: true)
  }

  func testRecoveryAddsTheMissingMembershipToTheExistingRecord() async throws {
    try await checkInterruptedRepeat(deleteRecord: false)
  }

  private func checkInterruptedRepeat(deleteRecord: Bool) async throws {
    let fixture = try makeFixture()
    let capture = try shortCapture()
    let original = try await RecordStore(persistence: fixture.store).ingest(
      voiceDraft(runID: UUID(), text: "repeat"), into: [RecordCollection.inboxID], voiceCapture: capture)
    let live = RecordStore(persistence: CatalogCommitCutoff(base: fixture.store))
    let run = UUID()
    try await assertCatalogCutoff {
      try await live.ingest(self.voiceDraft(runID: run, text: "repeat"), into: [RecordCollection.voiceInputID], voiceCapture: capture)
    }
    let pending = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertEqual(pending, [run])
    if deleteRecord { try await live.deleteRecord(original.id) }
    let staged = try await fixture.store.loadVoiceUtteranceFact(runID: run)
    let reopened = RecordStore(persistence: try reopen(fixture))
    let records = try await reopened.catalogSnapshot().records
    if deleteRecord {
      XCTAssertNil(staged)
      XCTAssertTrue(records.isEmpty)
    } else {
      XCTAssertEqual(staged?.existingRecordID, original.id)
      XCTAssertEqual(records.map(\.id), [original.id])
      let saved = try await reopened.record(id: original.id)
      XCTAssertEqual(Set(saved?.memberships.map(\.collectionID) ?? []), [RecordCollection.inboxID, RecordCollection.voiceInputID])
    }
    let remaining = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertTrue(remaining.isEmpty)
  }

  func testCancellingFirstReaderDoesNotCancelSharedRecovery() async throws {
    let fixture = try makeFixture()
    let capture = try shortCapture()
    let run = UUID()
    let initial = RecordStore(persistence: CatalogCommitCutoff(base: fixture.store))
    try await assertCatalogCutoff {
      try await initial.ingest(self.voiceDraft(runID: run, text: "recover"), into: [], voiceCapture: capture)
    }
    let recovering = expectation(description: "Reading the staged utterance")
    let release = AsyncStream<Void>.makeStream()
    let boundary = CatalogCommitCutoff(base: try reopen(fixture), interruptCatalog: false) {
      recovering.fulfill()
      for await _ in release.stream { break }
    }
    let store = RecordStore(persistence: boundary)
    let first = Task { try await store.catalogSnapshot() }
    await fulfillment(of: [recovering], timeout: 5)
    first.cancel()
    let second = Task { try await store.catalogSnapshot() }
    release.continuation.finish()
    do {
      _ = try await first.value
      XCTFail("The first caller was cancelled")
    } catch is CancellationError {}
    let catalog = try await second.value
    XCTAssertEqual(catalog.records.map { $0.header.provenance.workflowRunID }, [run])
    let pending = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertTrue(pending.isEmpty)
  }

  func testRecoveryBindsDictationToItsOriginalDraftOnce() async throws {
    try await checkDraftRecovery(deleteTarget: false)
  }

  func testRecoveryPreservesHistoryAfterOriginalDraftIsDeleted() async throws {
    try await checkDraftRecovery(deleteTarget: true)
  }

  func testFullDraftKeepsCatalogAccessibleUntilPendingDictationFits() async throws {
    let fixture = try makeFixture()
    let store = RecordStore(persistence: fixture.store)
    // The entry stores both the original and current text. Only the suggestion exceeds the node limit.
    let text = String(repeating: "a", count: RecordCatalogNode.maximumValueByteCount / 2 - 1_024)
    let entry = try await store.createBufferDraft(text: text)
    let loaded = try await store.bufferDraft(for: entry)
    let draft = try XCTUnwrap(loaded)
    let intent = BufferDraftInputIntent(
      entryID: entry, draftID: draft.id, revision: draft.revision, selection: .init(location: 0), editingSessionID: UUID())
    let run = UUID()
    let spoken = voiceDraft(runID: run, text: String(repeating: "b", count: 2_048))
    do {
      _ = try await store.ingestBufferDictation(spoken, recognitionText: "raw", for: intent, voiceCapture: shortCapture())
      XCTFail("The suggestion cannot fit in the draft")
    } catch let error as RecordStoreError {
      XCTAssertEqual(error, .payloadLimitReached)
    }

    let reopened = RecordStore(persistence: try reopen(fixture))
    let catalog = try await reopened.catalogSnapshot()
    XCTAssertTrue(catalog.records.isEmpty)
    let pending = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertEqual(pending, [run])
    _ = try await reopened.saveBufferDraft(entry, draftID: draft.id, expectedRevision: draft.revision, text: "shorter")

    let recovered = RecordStore(persistence: try reopen(fixture))
    let updated = try await recovered.bufferDraft(for: entry)
    XCTAssertEqual(updated?.text, "shorter")
    XCTAssertEqual(updated?.suggestions.map(\.id), [run])
    let restored = try await recovered.catalogSnapshot()
    XCTAssertEqual(restored.records.map { $0.header.provenance.workflowRunID }, [run])
    let remaining = try await fixture.store.pendingVoiceUtteranceRunIDs()
    XCTAssertTrue(remaining.isEmpty)
  }

  private func checkDraftRecovery(deleteTarget: Bool) async throws {
    let fixture = try makeFixture()
    let seed = RecordStore(persistence: fixture.store)
    let entry = try await seed.createBufferDraft(text: "existing")
    let other = try await seed.createBufferDraft(text: "other")
    let loaded = try await seed.bufferDraft(for: entry)
    let draft = try XCTUnwrap(loaded)
    let intent = BufferDraftInputIntent(
      entryID: entry, draftID: draft.id, revision: draft.revision, selection: .init(location: 2, length: 1), editingSessionID: UUID())
    let run = UUID()
    let capture = try shortCapture()
    let live = RecordStore(persistence: CatalogCommitCutoff(base: fixture.store))
    try await assertCatalogCutoff {
      try await live.ingestBufferDictation(self.voiceDraft(runID: run, text: "output"), recognitionText: "raw", for: intent, voiceCapture: capture)
    }
    if deleteTarget { try await live.discardBufferEntry(entry) }
    for _ in 0..<2 {
      let recovered = RecordStore(persistence: try reopen(fixture))
      let records = try await recovered.catalogSnapshot().records
      XCTAssertEqual(records.map { $0.header.provenance.workflowRunID }, [run])
      let actual = try await recovered.bufferDraft(for: entry)
      if deleteTarget {
        XCTAssertNil(actual)
      } else {
        XCTAssertEqual(actual?.suggestions, [.init(id: run, text: "output", recognitionText: "raw", intent: intent)])
        XCTAssertEqual(actual?.receivedInputIDs, [run])
      }
      let untouched = try await recovered.bufferDraft(for: other)
      XCTAssertEqual(untouched?.suggestions, [])
    }
  }

  func testVoiceQuotaRejectionIdentifiesTheAudioBudget() async throws {
    let fixture = try makeFixture()
    let boundary = CatalogCommitCutoff(base: fixture.store, interruptCatalog: false, rejectVoiceQuota: true)
    let store = RecordStore(persistence: boundary)
    let draft = voiceDraft(runID: UUID(), text: "voice")
    do {
      _ = try await store.ingest(draft, into: [], voiceCapture: shortCapture())
      XCTFail("The voice budget should reject the audio")
    } catch let error as VoiceUtteranceFactError {
      XCTAssertEqual(error, .storageFull)
    }
    let saved = try await store.ingest(draft, into: [])
    XCTAssertEqual(saved.record.payload, .text("voice"))
  }

  private func shortCapture() throws -> VoiceUtteranceCapture {
    VoiceUtteranceCapture(
      recognitionText: "recognized",
      audio: try CapturedAudio(durationSeconds: 0.1, format: .init(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16), inlineData: Data([1, 2])))
  }

  private func assertCatalogCutoff(_ operation: () async throws -> RecordProjection) async throws {
    do {
      _ = try await operation()
      XCTFail("The catalog write should have been interrupted")
    } catch let error as RecordStoreError {
      XCTAssertEqual(error, .persistenceUnavailable)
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
    let audio = Data("spoken-audio".utf8)
    let capture = try CapturedAudio(
      durationSeconds: 0.2,
      format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16),
      inlineData: audio
    )
    let store = RecordStore(persistence: fixture.store)
    let workflow = voiceWorkflow()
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

private actor CatalogCommitCutoff: RecordCatalogPersistenceStore {
  private let base: SQLitePersistenceStore
  private(set) var factVisibleBeforeCatalogCommit: VoiceUtteranceFact?

  private var interruptCatalog: Bool
  private let rejectVoiceQuota: Bool
  private let beforeVoiceRead: @Sendable () async -> Void

  init(
    base: SQLitePersistenceStore, interruptCatalog: Bool = true, rejectVoiceQuota: Bool = false,
    beforeVoiceRead: @escaping @Sendable () async -> Void = {}
  ) {
    self.base = base
    self.interruptCatalog = interruptCatalog
    self.rejectVoiceQuota = rejectVoiceQuota
    self.beforeVoiceRead = beforeVoiceRead
  }

  func loadRecordCatalog() async throws -> RecordCatalogRead? {
    try await base.loadRecordCatalog()
  }

  func loadRecordPayload(_ reference: RecordGraphPersistenceBlobReference) async throws -> Data {
    try await base.loadRecordPayload(reference)
  }

  func commitRecordCatalog(_ mutation: RecordCatalogMutation) async throws -> Int64 {
    guard interruptCatalog else { return try await base.commitRecordCatalog(mutation) }
    interruptCatalog = false
    if let runID = try await base.pendingVoiceUtteranceRunIDs().first {
      factVisibleBeforeCatalogCommit = try await base.loadVoiceUtteranceFact(runID: runID)
    }
    throw RecordStoreError.persistenceUnavailable
  }

  func commitVoiceUtteranceFact(_ fact: VoiceUtteranceFact) async throws {
    if rejectVoiceQuota { throw VoiceUtteranceFactError.storageFull }
    try await base.commitVoiceUtteranceFact(fact)
  }

  func loadVoiceUtteranceFact(runID: UUID) async throws -> VoiceUtteranceFact? {
    await beforeVoiceRead()
    return try await base.loadVoiceUtteranceFact(runID: runID)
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
