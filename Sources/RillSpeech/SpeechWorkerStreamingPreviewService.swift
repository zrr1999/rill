import RillSpeechContracts
import Foundation
import RillCore

/// Bridges the duplex worker protocol to the capture runtime's deliberately
/// small synchronous preview seam. The event reader is independent from the
/// audio callback; each callback only appends to a bounded 100 ms PCM buffer.
public actor SpeechWorkerStreamingPreviewService {
  private let supervisor: SpeechWorkerSupervisor
  private let settingsProvider: @Sendable () async throws -> LocalSpeechSettings
  private let measuredPeakObserver: @Sendable (String, UInt64) async -> Void

  public init(
    supervisor: SpeechWorkerSupervisor,
    settingsProvider: @escaping @Sendable () async throws -> LocalSpeechSettings,
    measuredPeakObserver: @escaping @Sendable (String, UInt64) async -> Void = { _, _ in }
  ) {
    self.supervisor = supervisor
    self.settingsProvider = settingsProvider
    self.measuredPeakObserver = measuredPeakObserver
  }

  public func makeSession(
    for request: AudioCaptureRequest
  ) async -> (any LocalSpeechStreamingPreviewSession)? {
    do {
      let settings = try await settingsProvider()
      guard let start = Self.streamStart(for: request, settings: settings) else { return nil }
      let workerSession = try await supervisor.startStreaming(start)
      return SpeechWorkerStreamingPreviewSession(
        workerSession: workerSession,
        modelID: start.modelID,
        keytermStatus: request.options.hints.keyterms.isEmpty ? .notRequested : .unsupported,
        measuredPeakObserver: measuredPeakObserver
      )
    } catch {
      return nil
    }
  }

  public func makeVADSession() async -> (any LocalSpeechStreamingPreviewSession)? {
    do {
      let settings = try await settingsProvider()
      let modelID = LocalSpeechModelCatalog.effectiveModelIdentifier(
        settings: settings
      )
      guard MLXAudioModelCatalog.distributableModelIdentifiers.contains(modelID),
        settings.enabledModelIDs.contains(modelID)
      else {
        return nil
      }
      let workerSession = try await supervisor.startStreaming(
        SpeechWorkerStreamStart(
          modelID: modelID,
          language: settings.language,
          keyterms: [],
          mode: .vadOnly,
          profile: .agent,
          priority: .voiceActivity,
          downloadIfNeeded: settings.downloadIfNeeded
        )
      )
      return SpeechWorkerStreamingPreviewSession(
        workerSession: workerSession,
        modelID: modelID,
        keytermStatus: .notRequested,
        measuredPeakObserver: measuredPeakObserver
      )
    } catch {
      return nil
    }
  }

  public func releaseLoadedModels() async throws {
    try await supervisor.releaseLoadedModel()
  }

  static func streamStart(for request: AudioCaptureRequest, settings: LocalSpeechSettings) -> SpeechWorkerStreamStart? {
    let livePreview = request.configuration.livePreviewEnabled
    guard livePreview || request.endpointControl != nil, let modelID = request.options.modelID,
      MLXAudioModelCatalog.distributableModelIdentifiers.contains(modelID), settings.enabledModelIDs.contains(modelID)
    else { return nil }
    let wakeWord = request.triggerEvent?.binding == .wakeWord
    let profile =
      request.configuration.streamingProfile.flatMap(SpeechWorkerStreamingProfile.init(rawValue:))
      ?? (wakeWord ? .agent : .realtime)
    // Pass the final decoder's hints only for a matching, admitted dictation.
    // The streaming decoder itself has no prompt support.
    let segment =
      profile == .realtime && livePreview && !wakeWord && request.options.allowsPauseSegmentation
      && request.audioLifetime?.runID == request.runID && request.audioLifetime?.isActive == true
    return SpeechWorkerStreamStart(
      modelID: modelID, language: request.options.language,
      keyterms: segment ? LocalSpeechRecognitionPolicy.sanitizedQwenHotwords(request.options.hints.keyterms) : [],
      mode: livePreview ? .vadAndTranscription : .vadOnly,
      profile: profile,
      priority: .interactive, downloadIfNeeded: settings.downloadIfNeeded,
      recognitionRunID: segment ? request.runID : nil)
  }

}

final class SpeechWorkerStreamingPreviewSession:
  LocalSpeechStreamingPreviewSession,
  @unchecked Sendable
{
  private struct State {
    var pendingSamples: [Float] = []
    var confirmed = ""
    var provisional = ""
    var completed = ""
    var terminalError: Error?
    var finishSent = false
    var pendingVoiceActivity: [SpeechWorkerVADActivity] = []
    var cachedConfirmedInput = ""
    var cachedConfirmedNonEmpty = false
    var hasCachedConfirmedNonEmpty = false
    var cachedCurrentCompleted = ""
    var cachedCurrentConfirmed = ""
    var cachedCurrentProvisional = ""
    var cachedCurrentSanitized = ""
    var hasCachedCurrentSanitized = false
  }

  private let workerSession: SpeechWorkerStreamingSession
  private let modelID: String
  let keytermStatus: RecognitionHintApplicationStatus
  private let measuredPeakObserver: @Sendable (String, UInt64) async -> Void
  private let lock = NSLock()
  private var state = State()
  private var eventTask: Task<Void, Never>?

  init(
    workerSession: SpeechWorkerStreamingSession,
    modelID: String,
    keytermStatus: RecognitionHintApplicationStatus,
    measuredPeakObserver: @escaping @Sendable (String, UInt64) async -> Void
  ) {
    self.workerSession = workerSession
    self.modelID = modelID
    self.keytermStatus = keytermStatus
    self.measuredPeakObserver = measuredPeakObserver
    eventTask = Task { [weak self] in
      do {
        for try await event in workerSession.events {
          self?.observe(event)
        }
      } catch {
        self?.record(error)
      }
    }
  }

  var providesVoiceActivity: Bool { true }
  var hasConfirmedText: Bool {
    enum Lookup {
      case cached(Bool)
      case compute(String)
    }

    let lookup: Lookup = lock.withLock {
      if state.hasCachedConfirmedNonEmpty, state.cachedConfirmedInput == state.confirmed {
        return .cached(state.cachedConfirmedNonEmpty)
      }
      return .compute(state.confirmed)
    }

    switch lookup {
    case .cached(let value):
      return value
    case .compute(let confirmed):
      let nonEmpty = !QwenStreamingText.sanitize(confirmed).isEmpty
      lock.withLock {
        if state.confirmed == confirmed {
          state.cachedConfirmedInput = confirmed
          state.cachedConfirmedNonEmpty = nonEmpty
          state.hasCachedConfirmedNonEmpty = true
        }
      }
      return nonEmpty
    }
  }

  deinit {
    eventTask?.cancel()
    let shouldCancel = lock.withLock { !state.finishSent }
    if shouldCancel {
      try? workerSession.cancel()
    }
  }

  func accept(samples: [Float]) throws -> String {
    guard samples.allSatisfy(\.isFinite) else {
      throw SpeechWorkerProtocolError.invalidFrame
    }
    let frames: [[Float]] = try lock.withLock {
      if let terminalError = state.terminalError { throw terminalError }
      guard !state.finishSent else { throw SpeechWorkerClientError.staleResponse }
      state.pendingSamples.append(contentsOf: samples)
      var frames: [[Float]] = []
      while state.pendingSamples.count
        >= SpeechWorkerStreamingProtocol.preferredSamplesPerFrame
      {
        frames.append(
          Array(
            state.pendingSamples.prefix(
              SpeechWorkerStreamingProtocol.preferredSamplesPerFrame
            )
          )
        )
        state.pendingSamples.removeFirst(
          SpeechWorkerStreamingProtocol.preferredSamplesPerFrame
        )
      }
      return frames
    }
    for frame in frames {
      try workerSession.append(samples: frame)
    }
    return currentText()
  }

  func finish() async throws -> String {
    let tail: [Float] = try lock.withLock {
      if let terminalError = state.terminalError { throw terminalError }
      guard !state.finishSent else { return [] }
      state.finishSent = true
      defer { state.pendingSamples.removeAll(keepingCapacity: false) }
      return state.pendingSamples
    }
    if !tail.isEmpty {
      try workerSession.append(samples: tail)
    }
    try workerSession.finish()
    await eventTask?.value
    if let terminalError = lock.withLock({ state.terminalError }) {
      throw terminalError
    }
    return currentText()
  }

  func drainVoiceActivity() -> [SpeechVoiceActivity] {
    lock.withLock {
      defer { state.pendingVoiceActivity.removeAll(keepingCapacity: true) }
      return state.pendingVoiceActivity.map {
        SpeechVoiceActivity(
          isSpeech: $0.isSpeech,
          durationSeconds: Double(MLXSileroVADConstants.chunkSampleCount) / 16_000
        )
      }
    }
  }

  func cancel() throws {
    let shouldCancel = lock.withLock { () -> Bool in
      guard !state.finishSent else { return false }
      state.finishSent = true
      state.pendingSamples.removeAll(keepingCapacity: false)
      return true
    }
    if shouldCancel { try workerSession.cancel() }
  }

  private func observe(_ event: SpeechWorkerStreamEvent) {
    if case .stats(let stats) = event {
      guard stats.peakMemoryBytes > 0 else { return }
      Task { [modelID, measuredPeakObserver] in
        await measuredPeakObserver(modelID, stats.peakMemoryBytes)
      }
      return
    }
    lock.withLock {
      switch event {
      case .transcriptUpdate(let update):
        state.confirmed = update.confirmed
        state.provisional = update.provisional
      case .completed(let previewText):
        state.completed = previewText
      case .failure(let code):
        state.terminalError = SpeechWorkerClientError.remoteFailure(code)
      case .vadActivity(let activity):
        state.pendingVoiceActivity.append(activity)
      case .accepted, .started, .speechStarted, .speechEnded:
        break
      case .stats:
        assertionFailure("Streaming stats must be handled before locking preview state.")
      }
    }
  }

  private func record(_ error: Error) {
    lock.withLock { state.terminalError = error }
  }

  private static func assembledRawText(
    completed: String,
    confirmed: String,
    provisional: String
  ) -> String {
    if !completed.isEmpty { return completed }
    if confirmed.isEmpty { return provisional }
    if provisional.isEmpty { return confirmed }
    return confirmed + " " + provisional
  }

  private func currentText() -> String {
    enum Lookup {
      case cached(String)
      case compute(completed: String, confirmed: String, provisional: String)
    }

    let lookup: Lookup = lock.withLock {
      if state.hasCachedCurrentSanitized,
        state.cachedCurrentCompleted == state.completed,
        state.cachedCurrentConfirmed == state.confirmed,
        state.cachedCurrentProvisional == state.provisional
      {
        return .cached(state.cachedCurrentSanitized)
      }
      return .compute(
        completed: state.completed,
        confirmed: state.confirmed,
        provisional: state.provisional
      )
    }

    switch lookup {
    case .cached(let cached):
      return cached
    case .compute(let completed, let confirmed, let provisional):
      let rawText = Self.assembledRawText(
        completed: completed,
        confirmed: confirmed,
        provisional: provisional
      )
      let sanitized = QwenStreamingText.sanitize(rawText)
      lock.withLock {
        if state.completed == completed,
          state.confirmed == confirmed,
          state.provisional == provisional
        {
          state.cachedCurrentCompleted = completed
          state.cachedCurrentConfirmed = confirmed
          state.cachedCurrentProvisional = provisional
          state.cachedCurrentSanitized = sanitized
          state.hasCachedCurrentSanitized = true
        }
      }
      return sanitized
    }
  }
}
