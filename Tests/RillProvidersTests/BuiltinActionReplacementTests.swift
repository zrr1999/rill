import XCTest
import Testing

@testable import RillCore
@testable import RillProviders

private actor RecordIngestionSpy: RecordIngestionSink {
  let storedID = RecordID()
  private var envelopes: [RecordCaptureEnvelope] = []

  func ingest(_ envelope: RecordCaptureEnvelope) async throws -> RecordProjection {
    envelopes.append(envelope)
    let record = Record(id: storedID, payload: envelope.draft.payload, provenance: envelope.draft.provenance)
    return RecordProjection(
      record: record,
      metadata: RecordMetadata(recordID: record.id),
      activity: RecordActivity(recordID: record.id),
      memberships: []
    )
  }

  func captured() -> [RecordCaptureEnvelope] { envelopes }
}

final class BuiltinActionReplacementTests: XCTestCase {
  func testRecordStoreActionForwardsDraftAndMultipleCollectionTargets() async throws {
    let first = RecordCollectionID()
    let second = RecordCollectionID()
    let ingestion = RecordIngestionSpy()
    let action = RecordStoreAction(ingestion: ingestion)
    var context = makeContext()
    context.actionConfiguration = .record(collections: [first, second], buffer: false)
    let draft = RecordDraft(
      payload: .text("stored text"),
      provenance: RecordProvenance(
        source: RecordSourceIdentity(kind: .workflow),
        workflowID: context.workflow.id,
        workflowRunID: context.runID
      )
    )

    let result = try await action.execute(record: draft, context: context)

    XCTAssertEqual(result, .storedRecord(ingestion.storedID))
    let captured = await ingestion.captured()
    let envelope = try XCTUnwrap(captured.first)
    XCTAssertEqual(envelope.draft, draft)
    XCTAssertEqual(envelope.requestedCollectionIDs, [first, second])
  }

  func testTextOnlyActionBridgeRejectsNonTextPayload() async throws {
    let action = TextOnlyProbeAction()

    do {
      _ = try await action.execute(
        record: RecordDraft(
          payload: .image(Data([1, 2, 3])),
          provenance: RecordProvenance(
            source: RecordSourceIdentity(kind: .workflow)
          )
        ),
        context: makeContext()
      )
      XCTFail("Expected unsupported payload rejection")
    } catch let error as OutputActionPayloadError {
      XCTAssertEqual(
        error,
        .unsupportedPayload(actionID: "text-only", payloadKind: .image)
      )
    }
  }

  func testOnlyPackagedVoiceOutputsTreatVoiceInputAsAPreference() async throws {
    let ingestion = RecordIngestionSpy()
    let action = RecordStoreAction(ingestion: ingestion)
    var context = makeContext()
    context.actionConfiguration = .record(collections: [RecordCollection.voiceInputID], buffer: false)
    let draft = RecordDraft(payload: .text("voice"), provenance: .init(source: .init(kind: .workflow)))
    for packaged in [false, true] {
      context.workflow.properties.isBuiltin = packaged
      _ = try await action.execute(record: draft, context: context)
    }
    let captures = await ingestion.captured()
    XCTAssertEqual(captures.map(\.requestedCollectionIDs), [[RecordCollection.voiceInputID], [RecordCollection.voiceInputID]])
    XCTAssertEqual(captures.map(\.optionalCollectionID), [nil, RecordCollection.voiceInputID])
  }
}

private struct TextOnlyProbeAction: OutputAction {
  let id = "text-only"

  func execute(record: RecordDraft, context _: ActionContext) async throws -> ActionResult {
    let text = try record.requireText(for: id)
    return .externalOutput(text)
  }
}

private func makeContext() -> ActionContext {
  ActionContext(
    runID: UUID(),
    workflow: WorkflowDefinition(
      name: "Store Record",
      plan: WorkflowPlan(
        setup: WorkflowSetupPhase(speechRoute: WorkflowSpeechRoute(recognizerID: "test.recognizer")),
        process: WorkflowProcessPhase(steps: [
          WorkflowProcessStep(kind: .recognizeSpeech), WorkflowProcessStep(kind: .resolveUncertainty, uncertaintyPolicy: .init()),
          WorkflowProcessStep(kind: .applyVocabulary),
        ]), output: WorkflowOutputPhase(actions: [OutputActionReference(id: RecordActionID.store)], deliveryPolicy: .init(strategy: .immediate))),
      ui: WorkflowUIConfig(symbolName: "tray.full", accentColorName: "blue")
    ),
    contextSnapshot: .empty,
    recognitionResult: RecognitionResult(rawText: "source", bestText: "source"),
    finalText: "stored text",
    startedAt: Date(timeIntervalSince1970: 1),
    finishedAt: Date(timeIntervalSince1970: 2)
  )
}

struct BufferDraftActionTests {
  @Test func recordActionCarriesRawRecognitionAndFrozenDraftIntent() async throws {
    let ingestion = RecordIngestionSpy()
    var context = makeContext()
    let intent = BufferDraftInputIntent(
      entryID: .init(bufferID: RecordBuffer.speechID, sequence: 1),
      draftID: UUID(), revision: 3, selection: .init(location: 2, length: 1), editingSessionID: UUID())
    context.bufferDraftInput = intent
    let capture = RecordDraft(payload: .text("polished"), provenance: .init(source: .init(kind: .workflow)))
    _ = try await RecordStoreAction(ingestion: ingestion).execute(record: capture, context: context)
    let envelope = try #require(await ingestion.captured().first)
    #expect(envelope.draftInput == intent)
    #expect(envelope.bufferEntryID == nil)
    #expect(envelope.recognitionText == "source")
    #expect(envelope.draft.payload.textValue == "polished")
  }
}
