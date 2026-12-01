import RillPlatform
@testable import RillRecords
@testable import RillWorkflows
import RillDomainTestSupport
import Foundation
import RillCore
import RillProviders
import RillPersistence
import Testing

struct BuiltinVoiceOutputTests {
  @Test(arguments: [WorkflowTitleKey.speechRecognition, .smartCleanup, .voiceAssistant], [false, true])
  func savesFinalTextBeforeDeliveryEvenWhenDeliveryFails(
    title: WorkflowTitleKey, deliveryFails: Bool
  ) async throws {
    let builtin = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.titleKey == title })
    guard
      case .resolved(let plan) = WorkflowExecutionPlanResolver.resolve(
        builtin, initiatedBy: builtin.trigger, recognizer: .localSpeech
      )
    else {
      Issue.record("Expected an executable built-in workflow")
      return
    }
    let workflow = plan.executionWorkflow
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("rill.sqlite")
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x42, count: AESGCMDataProtector.keyByteCount))
    let receipts = try SQLitePersistenceStore(databaseURL: url, localDataProtector: protector)
    let store = RecordStore(persistence: receipts)
    if title == .speechRecognition {
      _ = try await store.ingest(.init(payload: .text("recognized text"), provenance: .init(source: .init(kind: .systemClipboard))), into: [])
    }
    let probe = VoiceDeliveryProbe()
    let sinkID = title == .voiceAssistant ? SpeechOutputActionID.speak : "focused-application.insert"
    let bus = EventBus()
    let coordinator = makeTestSessionCoordinator(

      recognizerRegistry: SpeechRecognizerRegistry(recognizers: []),
      transformerRegistry: TextTransformerRegistry(transformers: [VoiceOutputTransformer()]),
      actionRegistry: OutputActionRegistry(actions: [
        RecordStoreAction(ingestion: RecordIngestionCoordinator(store: store)),
        VoiceDeliveryAction(id: sinkID, store: store, probe: probe, fails: deliveryFails),
      ]),
      candidateResolver: CandidateResolver(eventBus: bus), recordStore: store, eventBus: bus,
      runReceiptRecorder: WorkflowRunReceiptRecorder(repository: receipts, eventBus: bus)
    )

    _ = await coordinator.runReportingOutcome(
      workflow: workflow, contextSnapshot: .empty, preRecognizedText: "recognized text"
    )

    let records = try await store.snapshot().records
    #expect(records.count == 1)
    let saved = try #require(records.first)
    let deliveries = await probe.deliveries
    #expect(deliveries.count == 1)
    #expect(saved.record.payload.textValue == deliveries.first?.text)
    #expect(deliveries.first?.savedRecordCount == 1)
    #expect(saved.memberships.map(\.collectionID) == [RecordCollection.voiceInputID])
    let receipt = try #require(try await receipts.receipts(matching: .all).first)
    var expected: [WorkflowActionResultCode] = [.storedRecord, deliveryFails ? .failed : .externalOutput]
    let expectsPending = title != .voiceAssistant && !deliveryFails
    if expectsPending { expected.append(.storedRecord) }
    #expect(receipt.actionDetails.map(\.result) == expected)
    let pending = try await store.bufferSnapshot()
    #expect(pending.remainingCount == (expectsPending ? 1 : 0))
    #expect(pending.next?.state == (expectsPending ? .ready : nil))
    #expect(receipt.termination == (deliveryFails ? .partiallyCompleted(code: .processing) : .completed))

    guard title == .speechRecognition else { return }
    _ = await coordinator.runReportingOutcome(
      workflow: workflow, contextSnapshot: .empty, preRecognizedText: "recognized text"
    )
    let reopened = try SQLitePersistenceStore(databaseURL: url, localDataProtector: protector)
    let history = try await reopened.records(matching: .all)
    #expect(history.count == 2)
    let second = try #require(history.first { $0.runID != receipt.runID })
    let secondRunID = try #require(second.runID)
    let source = try #require(second.correctionSource)
    #expect(source.storedRecordID == saved.id)
    #expect(source.restrictedStepPreview?.storedRecordID == nil)
    let recordsAfterRestart = RecordStore(persistence: reopened, correctionHistory: reopened)
    #expect(try await recordsAfterRestart.catalogSnapshot().records.count == 1)
    let operationID = UUID()
    let subject = RecordTextCorrectionSubject.workflowRun(secondRunID)
    let correction = try await recordsAfterRestart.saveTextCorrection(subject: subject, text: "corrected", operationID: operationID)
    #expect(correction.record.provenance.derivedFrom == saved.id)
    #expect(correction.record.provenance.workflowRunID == second.runID)
    #expect(correction.record.provenance.workflowID == workflow.id)
    #expect(correction.record.provenance.workflow == workflow.presentation)
    #expect(try await recordsAfterRestart.saveTextCorrection(subject: subject, text: "corrected", operationID: operationID).id == correction.id)
  }
}

private struct VoiceOutputTransformer: TextTransformer {
  let id = "test.voice-output-transformer"
  let supportedKinds: [PostProcessStepKind] = [.normalizeWhitespace, .llmRewrite, .llmAnswer]

  func transform(text: String, step: PostProcessStep, context: TransformContext) async throws -> String {
    switch step.kind {
    case .llmRewrite: "Cleaned text"
    case .llmAnswer: "Assistant answer"
    default: text
    }
  }
}

private actor VoiceDeliveryProbe {
  struct Delivery: Sendable {
    let text: String
    let savedRecordCount: Int
  }
  var deliveries: [Delivery] = []
  func record(text: String, savedRecordCount: Int) {
    deliveries.append(Delivery(text: text, savedRecordCount: savedRecordCount))
  }
}

private struct VoiceDeliveryAction: OutputAction {
  let id: String
  let store: RecordStore
  let probe: VoiceDeliveryProbe
  let fails: Bool

  func execute(record: RecordDraft, context: ActionContext) async throws -> ActionResult {
    let text = try record.requireText(for: id)
    await probe.record(text: text, savedRecordCount: try await store.snapshot().records.count)
    return fails ? .failed("Delivery unavailable") : .externalOutput("Delivered")
  }
}
