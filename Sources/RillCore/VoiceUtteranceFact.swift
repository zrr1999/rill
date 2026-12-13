import Foundation

public enum VoiceUtteranceFactError: Error, LocalizedError, Sendable, Equatable {
  case unavailable
  case immutable
  case tooLarge
  case storageFull

  public var errorDescription: String? {
    switch self {
    case .unavailable:
      "The spoken utterance could not be stored before the record catalog commit."
    case .immutable:
      "This spoken utterance was already stored and its text cannot be changed."
    case .tooLarge:
      "The spoken utterance exceeds the local storage limit."
    case .storageFull:
      "The local utterance store is full. Delete saved voice Records to free space."
    }
  }
}

/// Audio and recognition captured for one workflow run.
///
/// The catalog transaction has not committed yet. The bytes are what a later
/// fact write must preserve.
public struct VoiceUtteranceCapture: Sendable, Equatable {
  public var recognitionText: String
  public var audio: CapturedAudio

  public init(recognitionText: String, audio: CapturedAudio) {
    self.recognitionText = recognitionText
    self.audio = audio
  }
}

/// One spoken utterance, committed before the record catalog transaction.
///
/// The spoken text and audio do not change after that commit. A later attempt
/// with the same run keeps the first audio and text. Killing the process before
/// the catalog commit leaves this fact recoverable.
public struct VoiceUtteranceFact: Sendable, Equatable {
  public static let maximumAudioByteCount = 32 * 1_024 * 1_024

  public var runID: UUID
  public var recognitionText: String
  public var payloadText: String
  public var audio: Data
  public var format: AudioFormat
  public var durationSeconds: Double
  public var createdAt: Date
  public var provenance: RecordProvenance
  public var collectionIDs: [RecordCollectionID]
  /// A reused Record owns the staged audio even before the catalog transaction.
  public var existingRecordID: RecordID?
  public var draftDestination: DraftDestination?

  public struct DraftDestination: Codable, Equatable, Sendable {
    public let intent: BufferDraftInputIntent
    public let recognitionText: String

    public init(intent: BufferDraftInputIntent, recognitionText: String) {
      self.intent = intent
      self.recognitionText = recognitionText
    }
  }

  public init(
    runID: UUID,
    recognitionText: String,
    payloadText: String,
    audio: Data,
    format: AudioFormat,
    durationSeconds: Double,
    createdAt: Date,
    provenance: RecordProvenance,
    collectionIDs: [RecordCollectionID]
  ) {
    self.runID = runID
    self.recognitionText = recognitionText
    self.payloadText = payloadText
    self.audio = audio
    self.format = format
    self.durationSeconds = durationSeconds
    self.createdAt = createdAt
    self.provenance = provenance
    self.collectionIDs = collectionIDs
  }

  public static func audioBytes(from audio: CapturedAudio) throws -> Data {
    if let inline = audio.inlineData, !inline.isEmpty {
      guard inline.count <= maximumAudioByteCount else { throw VoiceUtteranceFactError.tooLarge }
      return inline
    }
    guard let fileURL = audio.fileURL else { throw VoiceUtteranceFactError.unavailable }
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    guard size <= maximumAudioByteCount else { throw VoiceUtteranceFactError.tooLarge }
    try handle.seek(toOffset: 0)
    guard size > 0, let bytes = try handle.read(upToCount: Int(size)), bytes.count == size
    else { throw VoiceUtteranceFactError.unavailable }
    return bytes
  }

  /// Identity of what was said. Creation time and collection hints may differ
  /// when a second store action replays the same run.
  public func matchesSpokenContent(_ other: VoiceUtteranceFact) -> Bool {
    runID == other.runID
      && recognitionText == other.recognitionText
      && payloadText == other.payloadText
      && audio == other.audio
      && format == other.format
  }
}
