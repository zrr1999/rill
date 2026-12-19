import RillPlatform
import Foundation
import RillCore
import Testing
@testable import RillProviders

/// Opt-in provider evaluation using fixed synthetic text, without screen or history access.
struct TextRewriteEvaluationTests {
  private static let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

  private struct Sample: Decodable {
    let id: String
    let transcript: String
    let expected: String?
    let protectedLiterals: [String]?

    private enum CodingKeys: String, CodingKey {
      case id, transcript, expected
      case protectedLiterals = "protected_literals"
    }
  }

  private struct Observation: Encodable {
    let sampleID: String
    let contextual: Bool
    let repetition: Int
    let output: String?
    let matchesExpectedContent: Bool?
    let elapsedMilliseconds: Double
    let failed: Bool
    let fallback: Bool
  }

  private struct Report: Encodable {
    let model: String
    let startedAt: Date
    let observations: [Observation]
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["RILL_REWRITE_LIVE_EVALUATION"] == "1"))
  func cleanupPreservesUtterancesInsteadOfAnsweringThem() async throws {
    let environment = ProcessInfo.processInfo.environment
    let apiKey = try #require(environment["OPENAI_API_KEY"])
    let baseURL = try #require(environment["OPENAI_BASE_URL"])
    let model = try #require(environment["OPENAI_MODEL"])
    let settings = OpenAISettings(apiKey: apiKey, baseURL: baseURL, model: model)
    let transformer = OpenAITextRewriteTransformer(settingsProvider: { _ in settings })
    let startedAt = Date()
    let longForm = environment["RILL_REWRITE_LONG_FORM"] == "1"
    let corpus = longForm ? "long-form.json" : "cases.json"
    let samples = try JSONDecoder().decode(
      [Sample].self,
      from: Data(contentsOf: Self.root.appendingPathComponent("Evals/TextRewrite/\(corpus)")))
    try #require(!samples.isEmpty)
    for sample in samples {
      try #require((sample.expected == nil) == longForm)
      let literals = sample.protectedLiterals ?? []
      try #require(Set(literals.map { Data($0.utf8) }).count == literals.count)
      try #require(
        literals.allSatisfy {
          !$0.isEmpty && literalCount($0, in: sample.transcript) > 0 && literalCount($0, in: sample.expected ?? sample.transcript) > 0
        })
    }
    let workflow = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.preservesTranscriptContent })
    let step = try #require(workflow.plan.process.steps.first { $0.preservesContent }?.postProcessStep)
    var observations: [Observation] = []

    for repetition in 1...3 {
      for sample in samples {
        for contextual in (repetition.isMultiple(of: 2) ? [true, false] : [false, true]) {
          var context = TransformContext(
            runID: UUID(), workflow: workflow, contextSnapshot: .empty,
            recognitionResult: .init(rawText: sample.transcript, bestText: sample.transcript))
          if contextual {
            context.correctionRequest = .init(
              transcript: sample.transcript,
              imageSummary: .init(terms: ["Rill"], observations: []),
              authorization: .init(providerFingerprint: ContextProviderIdentity.fingerprint(settings)))
          }
          let start = ContinuousClock.now
          var output: String?
          var fallback = false
          do {
            output = try await transformer.transform(text: sample.transcript, step: step, context: context)
          } catch is CancellationError {
            await transformer.shutdown()
            throw CancellationError()
          } catch let error as any SpeechTextFallbackEligibleError {
            fallback = step.failurePolicy == .preserveInput && error.allowsSpeechTextFallback
          } catch {
            // A provider failure must not pass by substituting the expected transcript.
            output = nil
          }
          let elapsed = start.duration(to: .now).components
          // Long dictations have multiple valid phrasings. The reporter checks the annotated facts and edits.
          let matched = sample.expected.map { expected in
            output.map { normalized($0) == normalized(expected) && preservesLiterals($0, sample: sample) } ?? false
          }
          observations.append(
            .init(
              sampleID: sample.id, contextual: contextual, repetition: repetition,
              output: output, matchesExpectedContent: matched,
              elapsedMilliseconds: Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15,
              failed: output == nil, fallback: fallback))
          try EvaluationOutput.save(Report(model: model, startedAt: startedAt, observations: observations), settings: settings)
          if let matched {
            #expect(matched, "Cleanup changed the content or failed: \(sample.id), contextual=\(contextual), repetition=\(repetition)")
          }
        }
      }
    }
    await transformer.shutdown()
  }

  private func normalized(_ text: String) -> String {
    text.unicodeScalars.filter {
      !CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines).contains($0)
    }.map(String.init).joined()
  }

  private func preservesLiterals(_ output: String, sample: Sample) -> Bool {
    (sample.protectedLiterals ?? []).allSatisfy {
      literalCount($0, in: output) == literalCount($0, in: sample.expected ?? sample.transcript)
    }
  }

  private func literalCount(_ literal: String, in text: String) -> Int {
    guard !literal.isEmpty else { return 0 }
    var count = 0
    var start = text.startIndex
    while let range = text.range(of: literal, options: .literal, range: start..<text.endIndex) {
      count += 1
      start = range.upperBound
    }
    return count
  }

  @Test func protectedLiteralsRejectUnicodeNormalizationAndChangedCounts() {
    let sample = Sample(id: "fixture", transcript: "café.txt", expected: "café.txt", protectedLiterals: ["café.txt"])
    #expect(preservesLiterals("café.txt", sample: sample))
    #expect(!preservesLiterals("cafe\u{301}.txt", sample: sample))
    #expect(!preservesLiterals("café.txt café.txt", sample: sample))
  }
}
