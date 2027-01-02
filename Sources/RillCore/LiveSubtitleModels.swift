import Foundation

public enum LiveSubtitlePhase: String, Codable, Sendable, Equatable {
  case hidden
  case preparing
  case recording
  case listening
  case transcribing
  case finalizing
  case processing
  case failed
}

/// A run-scoped disclosure of whether the selected workflow can complete
/// without contacting a network service. The runtime freezes this value from
/// the same destination classifier used by the privacy gate.
public enum LiveSubtitleNetworkUsage: String, Codable, Sendable, Equatable {
  case offline
  case online
  case unknown
}

/// Safe to display over another application. Never carry provider errors,
/// workflow names, credential values or transcript text into the notice.
public enum RecordingStartFailure: String, Error, CaseIterable, Codable, Sendable {
  case noWorkflow
  case conflictingWorkflows
  case workflowUnavailable
  case microphonePermissionRequired
  case missingAPIKey
  case pendingAPIKey
  case inaccessibleAPIKey
  case invalidLanguageModel
  case verificationFailed
  case privacySettingsUnavailable
  case localSpeechUnavailable
}

public struct LiveSubtitleSnapshot: Codable, Sendable, Equatable {
  public var runID: UUID
  public var workflow: WorkflowPresentation?
  public var phase: LiveSubtitlePhase
  public var startFailure: RecordingStartFailure?
  public var confirmedText: String
  public var hypothesisText: String
  public var statusText: String?
  public var levelMeter: [Float]
  public var providerID: String?
  public var networkUsage: LiveSubtitleNetworkUsage?
  public var livePreviewPlacement: LivePreviewPlacement
  public var queuedRunCount: Int
  public var prefersCompactLayout: Bool
  public var recordingStartedAt: Date?
  public var maximumRecordingDurationSeconds: Double?
  public var recordingDurationIsUnlimited: Bool?
  public var canRemoveRecordingDurationLimit: Bool?
  public var updatedAt: Date

  public init(
    runID: UUID,
    workflow: WorkflowPresentation? = nil,
    phase: LiveSubtitlePhase,
    startFailure: RecordingStartFailure? = nil,
    confirmedText: String = "",
    hypothesisText: String = "",
    statusText: String? = nil,
    levelMeter: [Float] = [],
    providerID: String? = nil,
    networkUsage: LiveSubtitleNetworkUsage? = nil,
    livePreviewPlacement: LivePreviewPlacement = .overlay,
    queuedRunCount: Int = 0,
    prefersCompactLayout: Bool = false,
    recordingStartedAt: Date? = nil,
    maximumRecordingDurationSeconds: Double? = nil,
    recordingDurationIsUnlimited: Bool? = nil,
    canRemoveRecordingDurationLimit: Bool? = nil,
    updatedAt: Date = Date()
  ) {
    self.runID = runID
    self.workflow = workflow
    self.phase = phase
    self.startFailure = startFailure
    self.confirmedText = confirmedText
    self.hypothesisText = hypothesisText
    self.statusText = statusText
    self.levelMeter = levelMeter
    self.providerID = providerID
    self.networkUsage = networkUsage
    self.livePreviewPlacement = livePreviewPlacement
    self.queuedRunCount = queuedRunCount
    self.prefersCompactLayout = prefersCompactLayout
    self.recordingStartedAt = recordingStartedAt
    self.maximumRecordingDurationSeconds = maximumRecordingDurationSeconds
    self.recordingDurationIsUnlimited = recordingDurationIsUnlimited
    self.canRemoveRecordingDurationLimit = canRemoveRecordingDurationLimit
    self.updatedAt = updatedAt
  }
}

public extension LiveSubtitleSnapshot {
  var displayText: String {
    Self.joinedDisplayText([confirmedText, hypothesisText])
  }

  var isVisible: Bool {
    phase != .hidden
  }

  static func joinedDisplayText(_ parts: [String]) -> String {
    var totalUTF8Count = 0
    for part in parts {
      totalUTF8Count += part.utf8.count
    }
    guard totalUTF8Count > 0 else { return "" }

    var result = ""
    result.reserveCapacity(totalUTF8Count)
    var pendingSpace = false

    for part in parts {
      if !result.isEmpty {
        pendingSpace = true
      }
      for scalar in part.unicodeScalars {
        let isWhitespace =
          scalar.value <= 0x7F
          ? (scalar.value == 0x20 || (scalar.value >= 0x09 && scalar.value <= 0x0D))
          : scalar.properties.isWhitespace
        if isWhitespace {
          if !result.isEmpty {
            pendingSpace = true
          }
          continue
        }
        if pendingSpace {
          result.append(" ")
          pendingSpace = false
        }
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }
}
