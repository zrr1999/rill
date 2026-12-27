import CryptoKit
import Foundation
import RillSpeechContracts

/// Only independently decoded, contiguous PCM can be reused. A preview may have
/// missed pre-roll, dropped frames or stopped before the WAV writer drained.
struct DictationPrefix: Sendable {
  let start: SpeechWorkerStreamStart
  let generation: UInt64
  let sampleCount: Int
  let digest: SHA256.Digest
  let text: String
  let segmentCount: Int

  func matches(_ request: SpeechWorkerRequest) -> Bool {
    guard let payload = request.recognitionPayload else { return false }
    return generation == request.generation && start.recognitionRunID == payload.runID
      && start.modelID == payload.modelID && start.language == payload.language
      && start.keyterms == payload.keyterms && start.audioFormat.sampleRateHz == payload.audioFormat.sampleRateHz
      && start.audioFormat.channelCount == payload.audioFormat.channelCount
  }

  func verifiedTail(of samples: [Float]) -> ArraySlice<Float>? {
    guard samples.count - sampleCount >= 16_000 else { return nil }
    var hash = SHA256()
    samples.prefix(sampleCount).withUnsafeBytes { hash.update(bufferPointer: $0) }
    guard hash.finalize() == digest else { return nil }
    return samples.dropFirst(sampleCount)
  }
}

/// Owned by one worker stream. Keep at most a minute of undecoded mono PCM.
/// Never force a split through speech to stay within that limit.
final class DictationSegments {
  let start: SpeechWorkerStreamStart
  private let generation: UInt64
  private var hash = SHA256()
  private var decodedSamples = 0
  private var decodedSegments = 0
  private(set) var text = ""
  private(set) var samples: [Float] = []
  private var voicedSamples = 0
  private var quietSamples = 0
  private var boundary: Int?
  private var resumedSamples = 0
  private var decoding = false
  private var disabled = false

  init?(start: SpeechWorkerStreamStart, generation: UInt64) {
    guard start.recognitionRunID != nil, start.mode == .vadAndTranscription, start.profile == .realtime else { return nil }
    self.start = start
    self.generation = generation
  }

  var prefix: DictationPrefix? {
    guard decodedSegments > 0 else { return nil }
    return DictationPrefix(
      start: start, generation: generation, sampleCount: decodedSamples, digest: hash.finalize(),
      text: text, segmentCount: decodedSegments)
  }

  /// VAD offsets are absolute ends of 32 ms windows, independent of pipe frame boundaries.
  func append(_ input: [Float], observations: [MLXSileroVADObservation]) -> [Float]? {
    guard !disabled else { return nil }
    guard samples.count + input.count <= 60 * 16_000 else {
      disable()
      return nil
    }
    samples.append(contentsOf: input)
    guard !decoding else { return nil }
    let width = MLXSileroVADConstants.chunkSampleCount
    for observation in observations {
      let end = Int(observation.activity.sampleOffset) - decodedSamples
      guard end >= width, end <= samples.count else { continue }
      if observation.activity.isSpeech {
        quietSamples = 0
        voicedSamples += width
        if let boundary {
          resumedSamples += width
          // Do not queue a tiny or silent tail if the speaker is actually stopping.
          if resumedSamples >= 12_800, end - boundary >= 16_000 {
            decoding = true
            return Array(samples.prefix(boundary))
          }
        }
      } else {
        // Record the quiet interval before speech resumes. The onset can
        // exceed -40 dBFS a frame or two before Silero reports speech.
        let energy = samples[(end - width)..<end].reduce(Float.zero) { $0 + $1 * $1 }
        quietSamples = energy < Float(width) * 0.0001 ? quietSamples + width : 0
        if resumedSamples == 0, voicedSamples >= 8 * 16_000, end - quietSamples / 2 >= 18 * 16_000,
          quietSamples >= (end >= 30 * 16_000 ? 9 : 13) * width
        {
          boundary = end - quietSamples / 2
        }
      }
    }
    return nil
  }

  func complete(_ transcript: String?) {
    guard !disabled, let boundary, let transcript, !transcript.isEmpty,
      text.utf8.count + transcript.utf8.count + 1 <= SpeechWorkerStreamingProtocol.maximumTranscriptByteCount
    else {
      // Replay this entire uncommitted window to the new preview on failure.
      decoding = false
      disabled = true
      return
    }
    samples.prefix(boundary).withUnsafeBytes { hash.update(bufferPointer: $0) }
    samples.removeFirst(boundary)
    decodedSamples += boundary
    decodedSegments += 1
    text += (text.isEmpty ? "" : "\n") + transcript
    voicedSamples = resumedSamples
    quietSamples = 0
    resumedSamples = 0
    self.boundary = nil
    decoding = false
  }

  func disable() {
    disabled = true
    samples = []
  }
}
