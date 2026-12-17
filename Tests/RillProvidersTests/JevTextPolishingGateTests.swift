import Foundation
import os
import Testing

@testable import RillCore
@testable import RillProviders

@Suite(.serialized)
struct DecisionTextPolishingGateTests {
  @Test func longCleanupDoesNotAskTheShortUtteranceClassifierToSkipIt() async throws {
    let fixture = fixture()
    var cleanup = step
    cleanup.preservesContent = true
    let text = String(repeating: "中", count: 80)
    #expect(try await !fixture.gate.shouldSkip(text: text, step: cleanup, context: context(fixture.settings)))
    var segmented = context(fixture.settings)
    segmented.recognitionResult.metadata["provider.segment_count"] = "2"
    #expect(try await !fixture.gate.shouldSkip(text: "等一下。\n再发布。", step: cleanup, context: segmented))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
    #expect(try await fixture.gate.shouldSkip(text: "明天见。", step: cleanup, context: context(fixture.settings)))
    #expect(try await fixture.gate.shouldSkip(text: text, step: step, context: context(fixture.settings)))
    await fixture.gate.shutdown()
  }

  @Test func vocabularyReferencesBypassPredictionButEmptyVocabularyDoesNot() async throws {
    let fixture = fixture()
    var referenced = context(fixture.settings)
    referenced.correctionRequest = .init(transcript: "text", vocabularyReference: try .init(terms: ["Rill"]))
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: referenced))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
    referenced.correctionRequest?.vocabularyReference = try .init(terms: [])
    #expect(try await fixture.gate.shouldSkip(text: "text", step: step, context: referenced))
    await fixture.gate.shutdown()
  }

  @Test func cleanTextSkipsAndOnlyTranscriptAndInstructionsAreSent() async throws {
    let fixture = fixture()
    #expect(try await fixture.gate.shouldSkip(text: "请明天 10:30 开会。", step: step, context: context(fixture.settings)))
    let requests = PolishingURLProtocol.state.withLock { $0.requests }
    let request = try #require(requests.first)
    #expect(requests.count == 1)
    #expect(request.url?.absoluteString == "https://api.typesafe.ai/v1/systemone")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer unit-test-key")
    let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
    #expect(Set(body.keys) == ["model", "state", "questions"])
    #expect(body["state"] as? [String: String] == ["transcript": "请明天 10:30 开会。"])
    let encoded = String(decoding: request.httpBody!, as: UTF8.self)
    #expect(encoded.contains("workflow_instruction"))
    #expect(!encoded.contains("private-selected-text"))
    #expect(!encoded.contains("private-clipboard"))
    await fixture.gate.shutdown()
    #expect(fixture.settings.currentAuthorization() == nil)
  }

  @Test(arguments: [
    (0.98, 0.01, 0.01, 0.99), (0.05, 0.9, 0.05, 0.99),
    (0.05, 0.06, 0.89, 0.99), (0.01, 0.01, 0.98, 0.89),
  ])
  func neededUncertainAndLowConfidenceContinuePolishing(probabilities: (Double, Double, Double, Double)) async throws {
    let fixture = fixture(response: Self.response(probabilities))
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.count } == 1)
    await fixture.gate.shutdown()
  }

  @Test(arguments: [401, 403, 429, 529, 500, 302])
  func serviceFailuresFallBackWithoutRetry(status: Int) async throws {
    let fixture = fixture(status: status)
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.count } == 1)
    await fixture.gate.shutdown()
  }

  @Test(arguments: [
    "not JSON",
    response((0.01, 0.01, 0.98, 0.99)).replacingOccurrences(of: "jev-1.13.0", with: "other-model"),
    response((0.01, 0.01, 0.98, 0.99)).replacingOccurrences(of: "polishing", with: "unexpected"),
    response((0.01, 0.01, 0.98, 0.99)).replacingOccurrences(of: "\"2\":0.98", with: "\"2\":1.98"),
  ])
  func invalidPredictionsNeverSkip(response: String) async throws {
    let fixture = fixture(response: response)
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    await fixture.gate.shutdown()
  }

  @Test func disabledMissingKeysAndOversizedTextMakeNoRequest() async throws {
    let fixture = fixture()
    fixture.settings.setPolishingEnabled(false)
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    fixture.settings.clear()
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    try fixture.settings.setKey("unit-test-key")
    fixture.settings.setPolishingEnabled(true)
    #expect(try await !fixture.gate.shouldSkip(text: String(repeating: "中", count: 601), step: step, context: context(fixture.settings)))
    #expect(try await !fixture.gate.shouldSkip(text: "  ", step: step, context: context(fixture.settings)))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
    await fixture.gate.shutdown()
  }

  @Test func unrelatedWorkflowsAnswersAndContextualReferencesAreNotPredicted() async throws {
    let fixture = fixture()
    var custom = context(fixture.settings)
    var ungated = step
    ungated.decision = nil
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: ungated, context: custom))
    #expect(
      try await !fixture.gate.shouldSkip(
        text: "text", step: .init(kind: .llmAnswer, prompt: "Answer", reasoning: .some(.high)), context: context(fixture.settings)))
    var referenced = context(fixture.settings)
    referenced.correctionRequest = .init(transcript: "text", imageSummary: .init(terms: ["term"], observations: []))
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: referenced))
    #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
    custom.workflow.properties.isBuiltin = false
    #expect(try await fixture.gate.shouldSkip(text: "text", step: step, context: custom))
    await fixture.gate.shutdown()
  }

  @Test func privacyBlocksOriginalAndCurrentSourcesBeforeSend() async throws {
    for bundle in ["example.source", "example.target"] {
      let fixture = fixture()
      fixture.privacy.update(.init(sensitiveAppRules: [.init(bundleIdentifier: bundle, blocksCloudProcessing: true)]))
      await #expect(throws: CancellationError.self) {
        try await fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings))
      }
      #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
      await fixture.gate.shutdown()
    }
  }

  @Test func consentRevocationDiscardsPrediction() async throws {
    let fixture = fixture()
    PolishingURLProtocol.state.withLock {
      $0.onRequest = { fixture.settings.clear() }
    }
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    await fixture.gate.shutdown()
  }

  @Test func privacyRevocationDuringPredictionCancelsInsteadOfRewriting() async throws {
    let fixture = fixture()
    PolishingURLProtocol.state.withLock {
      $0.onRequest = {
        fixture.privacy.update(
          .init(sensitiveAppRules: [
            .init(bundleIdentifier: "example.source", blocksCloudProcessing: true)
          ]))
      }
    }
    await #expect(throws: CancellationError.self) {
      try await fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings))
    }
    await fixture.gate.shutdown()
  }

  @Test func timeoutFallsBackAndCancellationDoesNot() async throws {
    let fixture = fixture(timeout: .milliseconds(100), stalls: true)
    #expect(try await !fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)))
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings))
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    await fixture.gate.shutdown()
  }

  @Test func cancellationDuringRequestDrainsTheRequestWithoutReturningASkip() async throws {
    let fixture = fixture(stalls: true)
    let started = AsyncStream<Void>.makeStream()
    PolishingURLProtocol.state.withLock { $0.onRequest = { started.continuation.yield() } }
    let task = Task { try await fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings)) }
    for await _ in started.stream { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    await fixture.gate.shutdown()
    started.continuation.finish()
    #expect(PolishingURLProtocol.state.withLock { $0.requests.count } == 1)
  }

  @Test func unavailablePrivacyAndSecureInputMakeNoRequest() async throws {
    let fixture = fixture()
    var secure = context(fixture.settings)
    secure.contextSnapshot.focus.secureInput = true
    await #expect(throws: CancellationError.self) {
      try await fixture.gate.shouldSkip(text: "text", step: step, context: secure)
    }
    fixture.privacy.markUnavailable(reason: "test unavailable")
    await #expect(throws: CancellationError.self) {
      try await fixture.gate.shouldSkip(text: "text", step: step, context: context(fixture.settings))
    }
    #expect(PolishingURLProtocol.state.withLock { $0.requests.isEmpty })
    await fixture.gate.shutdown()
  }

  private var step: PostProcessStep {
    var step = PostProcessStep(kind: .llmRewrite, prompt: "Correct clear errors; preserve meaning and language.", reasoning: .some(.none))
    step.decision = .init(optional: true)
    return step
  }

  private func context(_ settings: DecisionModelSettingsSource) -> TransformContext {
    let workflow = WorkflowDefinition(
      name: "Cleanup",
      plan: WorkflowPlan(
        setup: WorkflowSetupPhase(speechRoute: WorkflowSpeechRoute(recognizerID: "local-speech")),
        process: WorkflowProcessPhase(
          steps: [
            WorkflowProcessStep(kind: .recognizeSpeech), WorkflowProcessStep(kind: .resolveUncertainty, uncertaintyPolicy: .init()),
            WorkflowProcessStep(kind: .applyVocabulary),
          ] + ([step]).map(WorkflowProcessStep.init)),
        output: WorkflowOutputPhase(actions: [.init(id: "record.store")], deliveryPolicy: .init(strategy: .immediate))),
      ui: .init(symbolName: "sparkles", accentColorName: "purple"),
      properties: .init())
    return .init(
      runID: UUID(), workflow: workflow,
      contextSnapshot: .init(
        focus: Self.focus("example.source"),
        clipboard: .init(plainText: "private-clipboard", changeCount: 0)),
      recognitionResult: .init(rawText: "text", bestText: "text"),
      modelSnapshot: .init(decisionAuthorization: settings.currentAuthorization()))
  }

  private static func focus(_ bundle: String) -> FocusSnapshot {
    .init(
      applicationName: "Editor", bundleIdentifier: bundle, processIdentifier: 123,
      focusedRole: nil, selectedText: "private-selected-text", secureInput: false)
  }

  private func fixture(
    response: String = response((0.01, 0.01, 0.98, 0.99)), status: Int = 200,
    timeout: Duration = .seconds(2), stalls: Bool = false
  ) -> (gate: DecisionTextPolishingGate, settings: DecisionModelSettingsSource, privacy: PrivacyPolicySettingsSource) {
    PolishingURLProtocol.state.withLock { $0 = .init(response: response, status: status, stalls: stalls) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PolishingURLProtocol.self]
    let settings = DecisionModelSettingsSource()
    try! settings.setKey("unit-test-key")
    settings.setPolishingEnabled(true)
    let privacy = PrivacyPolicySettingsSource(initialSettings: .defaults)
    let gate = DecisionTextPolishingGate(
      settings: settings, privacy: privacy,
      currentFocus: { Self.focus("example.target") }, client: .init(session: URLSession(configuration: configuration)),
      timeout: timeout)
    return (gate, settings, privacy)
  }

  private static func response(_ values: (Double, Double, Double, Double)) -> String {
    """
    {"model":"jev-1.13.0","answers":{"polishing":{"type":"score","score":\(values.1 + 2 * values.2),"confidence":\(values.3),"probabilities":{"0":\(values.0),"1":\(values.1),"2":\(values.2)}}},"usage":{"input_tokens":40,"output_tokens":10}}
    """
  }
}

private final class PolishingURLProtocol: URLProtocol {
  struct State {
    var response: String
    var status = 200
    var stalls = false
    var requests: [URLRequest] = []
    var onRequest: (@Sendable () -> Void)?
  }
  static let state = OSAllocatedUnfairLock(initialState: State(response: ""))
  override class func canInit(with _: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    var captured = request
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var body = Data()
      var buffer = [UInt8](repeating: 0, count: 1_024)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        body.append(contentsOf: buffer.prefix(count))
      }
      captured.httpBody = body
    }
    let fixture = Self.state.withLock { [captured] in
      $0.requests.append(captured)
      return $0
    }
    fixture.onRequest?()
    guard !fixture.stalls else { return }
    let response = HTTPURLResponse(url: request.url!, statusCode: fixture.status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(fixture.response.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
