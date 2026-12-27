import RillPlatform
import Foundation
import Testing
import RillCore
@testable import RillProviders

struct CleanupProtectionProviderTests {
  @Test(arguments: [false, true])
  func shortCleanupAcceptsEditsAroundANegation(contextual: Bool) async throws {
    let transcript = "那个我们我们先不要发正式版等测试通过以后再发"
    let output = "我们先不要发正式版，等测试通过以后再发。"
    let client = CleanupProtectionClient(output: output)
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client })
    var context = context(try cleanupWorkflow())
    if contextual { context.correctionRequest = .init(transcript: transcript) }
    let result = try await transformer.transformWithTrace(text: transcript, step: cleanupStep, context: context)
    #expect(result.text == output)
    #expect(result.trace.responseText == output)
    #expect(result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.cleanupFidelity))
    #expect(!result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.longFormCleanup))
    #expect(await client.inputs == [transcript])
    await transformer.shutdown()
  }

  @Test(arguments: [false, true])
  func oneCleanupRequestReceivesOrderedSegmentsAsData(contextual: Bool) async throws {
    let transcript = "等安装包签名。\n确认通过后，再创建 release。"
    let output = "等安装包签名确认通过后，再创建 release。"
    let client = CleanupProtectionClient(output: output)
    let transformer = OpenAITextRewriteTransformer(
      settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client },
      diagnosticReporter: { event in
        if event.event == DiagnosticEventName.providerOpenaiRewriteStarted.rawValue {
          await client.recordStart(DiagnosticEventSanitizer.sanitize(event))
        }
      })
    var context = context(try cleanupWorkflow())
    context.recognitionResult.metadata["provider.segment_count"] = "2"
    if contextual { context.correctionRequest = .init(transcript: transcript, vocabularyReference: try .init(terms: ["Rill"])) }
    let result = try await transformer.transformWithTrace(text: transcript, step: cleanupStep, context: context)
    #expect(result.trace.systemPrompt.contains("分成 2 段独立识别"))
    #expect(await client.start?.metadata["provider.segment_count"] == "2")
    #expect(result.text == output)
    #expect(await client.inputs == [transcript])
    for value in ["1", "-1", "2\nother instructions"] {
      context.recognitionResult.metadata["provider.segment_count"] = value
      #expect(cleanupStep.dictationSegments(in: context) == nil)
    }
    await transformer.shutdown()
  }

  @Test(arguments: [false, true])
  func longCleanupCanRephraseAroundNegationWithoutChangingTheSubject(contextual: Bool) async throws {
    let transcript = """
      嗯那个我想说的就是说我们我们先把预览版发给小林试一下今天不要发布正式版除非小林明确说测试通过否则也不要给客户发下载链接还有就是明天下午的演示可能要换到线上能不能请你先问一下小周再告诉我
      """
    let proposed = "先把预览版发给小林试一下。今天不要发布正式版。除非小林明确说测试通过，否则也不要给客户发下载链接。\n\n明天下午的演示可能要换到线上，能不能请你先问一下小周再告诉我？"
    let client = CleanupProtectionClient(output: proposed)
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client })
    var context = context(try cleanupWorkflow())
    if contextual {
      context.correctionRequest = .init(transcript: transcript, vocabularyReference: try .init(terms: ["private-term"]))
    }
    let result = try await transformer.transformWithTrace(text: contextual ? "short" : transcript, step: cleanupStep, context: context)
    #expect(result.text == proposed)
    #expect(result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.longFormCleanup))
    #expect(result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.cleanupFidelity))
    #expect(!result.trace.systemPrompt.contains("private-term"))
    #expect(result.trace.workflowPrompt == (contextual ? "" : LLMTextProcessing.cleanupPrompt))
    #expect(await client.inputs == [transcript])
    await transformer.shutdown()
  }

  @Test func longFormRequiresAnExplicitCleanupStepAndCountsCharacters() {
    let short = String(repeating: "中 ", count: 79)
    let long = short + "文"
    #expect(!cleanupStep.usesLongFormCleanup(for: short))
    #expect(cleanupStep.usesLongFormCleanup(for: long))
    var step = cleanupStep
    step.preservesContent = false
    #expect(!step.usesLongFormCleanup(for: long))
    step.preservesContent = true
    step.kind = .llmAnswer
    #expect(!step.usesLongFormCleanup(for: long))
  }

  @Test(arguments: [false, true], ["gpt-5.6-luna", LLMTextProcessing.deepSeekModel])
  func completedCleanupKeepsTheSameValuesDespiteFormatting(contextual: Bool, model: String) async throws {
    let transcript = "预算五百元，请查看 https://example.com/v1 并检查 requestID"
    let output = "预算 500 元，请查看 https://example.com/v1 并检查 requestID。"
    let client = CleanupProtectionClient(output: output)
    let settings = OpenAISettings(
      apiKey: "synthetic-test-key", baseURL: model.hasPrefix("deepseek") ? LLMTextProcessing.deepSeekBaseURL : OpenAISettings.defaultBaseURL, model: model)
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in settings }, clientFactory: { client })
    let workflow = try cleanupWorkflow()
    var context = context(workflow)
    if contextual {
      context.correctionRequest = .init(
        transcript: transcript, imageSummary: .init(terms: ["requestId"], observations: []),
        authorization: .init(providerFingerprint: ContextProviderIdentity.fingerprint(settings)))
    }
    let result = try await transformer.transformWithTrace(text: contextual ? "unrelated upstream text" : transcript, step: cleanupStep, context: context)
    #expect(result.text == output)
    #expect(result.trace.responseText == output)
    #expect(result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.cleanupFidelity))
    #expect(await client.inputs == [transcript])
    await transformer.shutdown()
  }

  @Test(arguments: [false, true], ["gpt-5.6-luna", LLMTextProcessing.deepSeekModel])
  func cleanupChecksTheActualRequestEvenWhenAReferenceSuggestsDifferentCode(contextual: Bool, model: String) async throws {
    let transcript = "预算500元，请查看 https://example.com/v1 并检查 requestID"
    let settings = OpenAISettings(
      apiKey: "synthetic-test-key", baseURL: model.hasPrefix("deepseek") ? LLMTextProcessing.deepSeekBaseURL : OpenAISettings.defaultBaseURL, model: model)
    var context = context(try cleanupWorkflow())
    if contextual {
      context.correctionRequest = .init(
        transcript: transcript, imageSummary: .init(terms: ["requestId"], observations: []),
        authorization: .init(providerFingerprint: ContextProviderIdentity.fingerprint(settings)))
    }
    for (original, changed) in [("500", "5000"), ("预算", "另加 $100，预算"), ("/v1", "/v1/"), ("requestID", "requestId")] {
      let output = transcript.replacingOccurrences(of: original, with: changed)
      let client = CleanupProtectionClient(output: output)
      let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in settings }, clientFactory: { client })
      await #expect(throws: OpenAITextRewriteError.invalidResponse) {
        _ = try await transformer.transformWithTrace(text: contextual ? output : transcript, step: cleanupStep, context: context)
      }
      #expect(await client.inputs == [transcript])
      await transformer.shutdown()
    }
  }

  @Test(arguments: [false, true])
  func cleanupCanAddSentenceBoundariesAndListMarkers(contextual: Bool) async throws {
    let output = "1. 先接接口。\n2. 文档暂时不改。"
    let client = CleanupProtectionClient(output: output)
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client })
    var context = context(try cleanupWorkflow())
    if contextual { context.correctionRequest = .init(transcript: "先接接口 文档暂时不改") }
    let result = try await transformer.transformWithTrace(text: "先接接口 文档暂时不改", step: cleanupStep, context: context)
    #expect(result.text == output)
    #expect(result.trace.responseText == output)
  }

  @Test(arguments: [PostProcessStepKind.llmRewrite, .llmAnswer])
  func customInstructionsDoNotReceiveCleanupGuidance(kind: PostProcessStepKind) async throws {
    var workflow = try cleanupWorkflow()
    let instruction = "Translate the words and numbers into English."
    let step = PostProcessStep(kind: kind, prompt: instruction, reasoning: .some(.none))
    workflow.plan.process.steps = [.init(kind: .init(postProcessKind: kind), prompt: instruction, reasoning: .some(.none))]
    let client = CleanupProtectionClient(output: "Five hundred yuan.")
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client })
    let result = try await transformer.transformWithTrace(text: "五百元", step: step, context: context(workflow))
    #expect(result.text == "Five hundred yuan.")
    #expect(!result.trace.systemPrompt.contains(OpenAITextRewriteTransformer.cleanupFidelity))
    await transformer.shutdown()
  }

  @Test func answerTaskUsesAnswerSemantics() async throws {
    let workflow = try cleanupWorkflow()
    let client = CleanupProtectionClient(output: "预算2000元。")
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in .init(apiKey: "test") }, clientFactory: { client })
    #expect(
      try await transformer.transform(
        text: "预算五百元", step: .init(kind: .llmAnswer, prompt: "Answer directly.", reasoning: .some(.high)), context: context(workflow)) == "预算2000元。")
  }

  private var cleanupStep: PostProcessStep {
    var step = PostProcessStep(kind: .llmRewrite, prompt: LLMTextProcessing.cleanupPrompt, reasoning: .some(.none))
    step.preservesContent = true
    return step
  }

  private func cleanupWorkflow() throws -> WorkflowDefinition {
    try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.preservesTranscriptContent })
  }

  private func context(_ workflow: WorkflowDefinition) -> TransformContext {
    .init(runID: UUID(), workflow: workflow, contextSnapshot: .empty, recognitionResult: .init(rawText: "预算五百元", bestText: "预算五百元"))
  }
}

private actor CleanupProtectionClient: OpenAIResponsesServing {
  let output: String
  private(set) var start: DiagnosticEvent?
  func recordStart(_ event: DiagnosticEvent) { start = event }
  private(set) var inputs: [String] = []
  init(output: String) { self.output = output }
  func createResponse(request: OpenAIResponsesRequest, apiKey: String) async throws -> OpenAIResponsesResult {
    inputs.append(request.input)
    return .init(status: .completed, outputText: output, containsRefusal: false, httpStatusCode: 200)
  }
}
