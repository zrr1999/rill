import Foundation
import RillCore
import RillSpeechContracts
import Testing
@testable import RillMLXRuntime

struct DictationSegmentsTests {
  private let start = SpeechWorkerStreamStart(
    modelID: MLXAudioModelID.qwen3ASR06BInt8.rawValue, language: "zh", keyterms: ["Swift"], mode: .vadAndTranscription,
    profile: .realtime, priority: .interactive, recognitionRunID: UUID())

  @Test func contiguousWindowsUsePauseMidpointsAndVerifyTheSealedSamples() throws {
    let segments = try #require(DictationSegments(start: start, generation: 1))
    var audio = Fixture(segments: segments)
    audio.feed(600, speech: true)
    audio.feed(16, speech: false)
    #expect(audio.windows.isEmpty)
    audio.feed(1, speech: false, level: 0.3)
    audio.feed(47, speech: true)
    #expect(audio.windows.map(\.count) == [608 * 512])
    #expect(segments.prefix == nil)
    segments.complete("上一句。")
    audio.feed(560, speech: true)
    audio.feed(20, speech: false)
    audio.feed(52, speech: true)
    #expect(audio.windows.map(\.count) == [608 * 512, 626 * 512])
    segments.complete("下一句。")
    let prefix = try #require(segments.prefix)
    #expect(prefix.text == "上一句。\n下一句。")
    #expect(prefix.segmentCount == 2)
    let tail = try #require(prefix.verifiedTail(of: audio.samples))
    #expect(audio.windows.flatMap { $0 } + Array(tail) == audio.samples)
    #expect(prefix.verifiedTail(of: Array(audio.samples.prefix(prefix.sampleCount + 10))) == nil)
    var changed = audio.samples
    changed[prefix.sampleCount - 1] += 0.01
    #expect(prefix.verifiedTail(of: changed) == nil)
    #expect(prefix.verifiedTail(of: Array(audio.samples.dropFirst())) == nil)
  }

  @Test func ignoresShortGapsLoudNoiseQuietSpeechAndUnbrokenMonologues() throws {
    let segments = try #require(DictationSegments(start: start, generation: 1))
    var audio = Fixture(segments: segments)
    audio.feed(240, speech: true)
    audio.feed(24, speech: false)
    audio.feed(350, speech: true)
    audio.feed(6, speech: false)
    audio.feed(60, speech: true)
    audio.feed(25, speech: false, level: 0.1)
    audio.feed(80, speech: true)
    audio.feed(25, speech: true, level: 0.001)
    audio.feed(1_200, speech: true)
    audio.feed(20, speech: false)
    audio.feed(70, speech: true)
    #expect(audio.windows.isEmpty)
    #expect(segments.samples.isEmpty)
    #expect(segments.prefix == nil)
  }

  @Test func failedSegmentLeavesAllUndecodedAudioInTheTail() throws {
    let segments = try #require(DictationSegments(start: start, generation: 1))
    var audio = Fixture(segments: segments)
    for output in ["已识别", ""] {
      audio.feed(600, speech: true)
      audio.feed(18, speech: false)
      audio.feed(50, speech: true)
      segments.complete(output)
    }
    let prefix = try #require(segments.prefix)
    #expect(prefix.segmentCount == 1)
    #expect(prefix.sampleCount == 609 * 512)
    #expect(prefix.verifiedTail(of: audio.samples)?.count == audio.samples.count - 609 * 512)
    let payload = SpeechWorkerRecognitionPayload(
      runID: try #require(start.recognitionRunID), modelID: start.modelID, language: start.language, keyterms: start.keyterms,
      threadCount: 1, audioFilePath: "/tmp/rill-test.wav", audioDurationSeconds: 42, audioFormat: start.audioFormat)
    func matches(_ payload: SpeechWorkerRecognitionPayload, generation: UInt64 = 1) -> Bool {
      prefix.matches(.init(requestID: UUID(), generation: generation, payload: payload))
    }
    #expect(matches(payload))
    #expect(!matches(payload, generation: 2))
    var mismatch = payload
    mismatch.runID = UUID()
    #expect(!matches(mismatch))
    mismatch = payload
    mismatch.keyterms = []
    #expect(!matches(mismatch))
    mismatch = payload
    mismatch.language = "en"
    #expect(!matches(mismatch))
    mismatch = payload
    mismatch.modelID = "another-model"
    #expect(!matches(mismatch))
  }

  private struct Fixture {
    let segments: DictationSegments
    var samples: [Float] = []
    var windows: [[Float]] = []

    mutating func feed(_ count: Int, speech: Bool, level: Float? = nil) {
      for _ in 0..<count {
        let chunk = Array(repeating: level ?? (speech ? 0.2 : 0), count: 512)
        samples.append(contentsOf: chunk)
        let observation = MLXSileroVADObservation(
          activity: .init(probability: speech ? 1 : 0, isSpeech: speech, sampleOffset: UInt64(samples.count)), transition: nil)
        if let window = segments.append(chunk, observations: [observation]) { windows.append(window) }
      }
    }
  }
}
