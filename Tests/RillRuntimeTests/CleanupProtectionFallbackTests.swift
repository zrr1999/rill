import RillPlatform
import Foundation
import RillCore
import RillDomainTestSupport
import RillKnowledge
import Testing
@testable import RillProviders
@testable import RillWorkflows

struct CleanupProtectionFallbackTests {
  @Test(arguments: [false, true], CleanupReply.allCases)
  func deliversCompletedEditOrFallsBackOnce(contextual: Bool, reply: CleanupReply) async throws {
    let settings = OpenAISettings(apiKey: "synthetic-test-key")
    let client = CleanupClient(reply: reply)
    let bus = EventBus()
    let diagnostics = DiagnosticsRecorder(eventBus: bus)
    let transformer = OpenAITextRewriteTransformer(
      settingsProvider: { _ in settings }, clientFactory: { client }, rewriteTimeout: reply == .timeout ? .zero : .seconds(5),
      diagnosticReporter: { await diagnostics.record($0) })
    let receipts = InMemoryWorkflowRunReceiptRepository()
    let output = CleanupFallbackOutput()
    var workflow = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.preservesTranscriptContent })
    workflow.plan.output.actions = [.init(id: output.id)]
    let coordinator = makeTestSessionCoordinator(
      recognizerRegistry: .init(recognizers: [CleanupFallbackRecognizer()]),
      transformerRegistry: .init(transformers: [WhitespaceNormalizerTransformer(), transformer]),
      actionRegistry: .init(actions: [output]), candidateResolver: CandidateResolver(eventBus: bus),
      eventBus: bus, diagnostics: diagnostics, runReceiptRecorder: WorkflowRunReceiptRecorder(repository: receipts))
    let runID = UUID()
    let preparation =
      contextual
      ? RunContextPreparation.skipped(
        authorization: .init(providerFingerprint: ContextProviderIdentity.fingerprint(settings)),
        audioLifetime: AudioCaptureLifetime(runID: runID), screenEnabled: false, memoryEnabled: false,
        status: .disabled, vocabularyReference: try CorrectionVocabularyReference(terms: ["Rill"]))
      : nil
    let audio = try CapturedAudio(
      durationSeconds: 0.3, format: .init(sampleRateHz: 16_000, channelCount: 1, encoding: .pcm16),
      inlineData: Data([0, 0]))
    let outcome = await coordinator.runReportingOutcome(
      workflow: workflow, runID: runID, capturedAudio: audio, contextSnapshot: .empty, contextPreparation: preparation)
    guard case .completed(let summary) = outcome else {
      Issue.record("Expected the recognized text to be delivered: \(outcome)")
      return
    }
    let completed = reply == .completed
    let expected = completed ? "预算 500 元。" : "预算五百元"
    #expect(summary.finalText == expected)
    #expect(await output.texts == [expected])
    #expect(await client.inputs == (reply == .timeout ? [] : ["预算五百元"]))
    let textStep = try #require(summary.correctionSource?.processingSteps?.last)
    #expect(textStep.kind == .llmRewrite)
    #expect(textStep.result == (completed ? .completed : .skipped))
    #expect(textStep.outputText == expected)
    #expect((summary.correctionSource?.languageModelTraces ?? []).map(\.responseText) == (completed ? [expected] : []))
    #expect(summary.correctionSource?.references?.vocabulary?.status == (contextual ? (completed ? .sent : .deliveryUnconfirmed) : nil))
    let receipt = try #require(try await receipts.receipts(matching: .init(runID: runID)).first)
    let rewriteReceipt = try #require(receipt.stepDetails.last)
    #expect(rewriteReceipt.kind == .llmRewrite)
    #expect(rewriteReceipt.result == textStep.result)
    #expect(receipt.actionDetails.count == 1)
    let events = await diagnostics.snapshot()
    let eventName = completed ? "provider.openai.rewrite.completed" : "provider.openai.rewrite.failed"
    let event = try #require(events.first { $0.event == eventName })
    #expect(event.metadata["outcome"] == reply.rawValue)
    let fallbacks = events.filter { $0.event == "session.transform.fallback" && $0.metadata["stepKind"] == "llmRewrite" }
    #expect(fallbacks.compactMap { $0.metadata["outcome"] } == (completed ? [] : ["preserved"]))
    await transformer.shutdown()
  }
}

enum CleanupReply: String, CaseIterable, Sendable {
  case completed
  case changedQuantity = "content-rejected"
  case empty = "invalid-response"
  case incomplete
  case timeout = "timed-out"
  case networkFailure = "network-failed"
}

private struct CleanupFallbackRecognizer: SpeechRecognizer {
  let id = "local-speech"
  func recognize(_ request: RecognitionRequest) async throws -> RecognitionResult {
    .init(rawText: "预算五百元", bestText: "预算五百元")
  }
}

private actor CleanupClient: OpenAIResponsesServing {
  let reply: CleanupReply
  init(reply: CleanupReply) { self.reply = reply }
  private(set) var inputs: [String] = []
  func createResponse(request: OpenAIResponsesRequest, apiKey: String) async throws -> OpenAIResponsesResult {
    inputs.append(request.input)
    switch reply {
    case .completed:
      return .init(status: .completed, outputText: "预算 500 元。", containsRefusal: false, httpStatusCode: 200)
    case .changedQuantity:
      return .init(status: .completed, outputText: "预算两千元。", containsRefusal: false, httpStatusCode: 200)
    case .empty:
      return .init(status: .completed, outputText: " \n ", containsRefusal: false, httpStatusCode: 200)
    case .incomplete:
      return .init(status: .incomplete, outputText: "预算 5", containsRefusal: false, httpStatusCode: 200)
    case .timeout:
      throw URLError(.timedOut)
    case .networkFailure:
      throw URLError(.notConnectedToInternet)
    }
  }
}

private actor CleanupFallbackOutput: OutputAction {
  nonisolated let id = "cleanup-test.output"
  private(set) var texts: [String] = []
  func execute(record: RecordDraft, context: ActionContext) async throws -> ActionResult {
    texts.append(try record.requireText(for: id))
    return .copiedToClipboard
  }
}
