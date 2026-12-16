@preconcurrency import AVFoundation
import Foundation
import OSLog

/// Supplies unprocessed microphone PCM to the process-wide KWS/STT hub.
///
/// The existing processor still owns lifecycle, buffering, endpoint energy,
/// and restart behavior. This factory changes only the physical frontend:
/// VoiceProcessingIO is intentionally not enabled because its speech DSP can
/// attenuate a wake phrase by tens of decibels during continuous capture.
struct LiveRawMicrophoneAudioEngineSessionFactory:
  AppleVoiceProcessingAudioEngineSessionFactory
{
  func makeSession(inputDeviceID: AppleVoiceProcessingInputDeviceID?)
    -> any AppleVoiceProcessingAudioEngineSession
  {
    LiveRawMicrophoneAudioEngineSession(inputDeviceID: inputDeviceID)
  }
}

final class LiveRawMicrophoneAudioEngineSession:
  AppleVoiceProcessingAudioEngineSession,
  @unchecked Sendable
{
  private static let logger = Logger(
    subsystem: "dev.zrr.Rill",
    category: "raw-microphone-capture"
  )

  private let engine: AVAudioEngine
  private let inputDeviceID: AppleVoiceProcessingInputDeviceID?
  private let configurationReuseState = AppleVoiceProcessingConfigurationReuseState()
  private let tearDownLock = NSLock()
  private let configurationChangeLock = NSLock()
  private let diagnosticsLock = NSLock()

  private var configuredInputFormat: AppleVoiceProcessingIOFormat?
  private var isTapInstalled = false
  private var configurationChangeObserver: NSObjectProtocol?
  private var configurationChangePolicy = AppleVoiceProcessingConfigurationChangePolicy()
  private var lastDiagnosticsUptime = TimeInterval.zero

  init(inputDeviceID: AppleVoiceProcessingInputDeviceID?, engine: AVAudioEngine = AVAudioEngine()) {
    self.engine = engine
    self.inputDeviceID = inputDeviceID
  }

  func configureVoiceProcessing() throws {
    guard configurationReuseState.requiresConfiguration else { return }
    guard !engine.isRunning else {
      throw AppleVoiceProcessingAudioError.engineMustBeStopped
    }

    do {
      try MicrophoneInput.selectDevice(inputDeviceID, on: engine.inputNode.audioUnit)
      guard let inputFormat = MicrophoneInput.format(on: engine.inputNode) else {
        throw AppleVoiceProcessingAudioError.invalidInputFormat
      }
      configuredInputFormat = AppleVoiceProcessingIOFormat(audioFormat: inputFormat)
      configurationReuseState.markConfigured()
    } catch {
      configuredInputFormat = nil
      configurationReuseState.invalidate()
      throw error
    }
  }

  func start(
    format: AppleVoiceProcessingCaptureFormat,
    bufferHandler: @escaping @Sendable ([Float]) -> Void,
    failureHandler: @escaping @Sendable (AppleVoiceProcessingAudioError) -> Void
  ) throws {
    guard configurationReuseState.isConfigured else {
      throw AppleVoiceProcessingAudioError.engineWasNotConfigured
    }
    guard !engine.isRunning else {
      throw AppleVoiceProcessingAudioError.engineMustBeStopped
    }

    let inputNode = engine.inputNode
    guard let inputFormat = MicrophoneInput.format(on: inputNode) else {
      throw AppleVoiceProcessingAudioError.invalidInputFormat
    }
    guard configuredInputFormat?.matches(inputFormat) == true else {
      configurationReuseState.invalidate()
      throw AppleVoiceProcessingAudioError.inputConfigurationChanged
    }
    let tap = try AppleVoiceProcessingCaptureConverter.makeTap(
      format: format,
      bufferHandler: bufferHandler,
      failureHandler: failureHandler
    ) { [weak self] conversion in
      if self?.shouldReportDiagnostics(conversion) == true {
        conversion.diagnostics.log(to: Self.logger, source: "Raw")
      }
    }
    inputNode.installTap(onBus: 0, bufferSize: format.bufferFrameCount, format: nil, block: tap)
    isTapInstalled = true

    do {
      configurationChangeLock.withLock {
        configurationChangePolicy = AppleVoiceProcessingConfigurationChangePolicy()
      }
      configurationChangeObserver = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange,
        object: engine,
        queue: nil
      ) { [weak self] _ in
        guard let self else { return }
        let shouldFailCapture = self.configurationChangeLock.withLock {
          self.configurationChangePolicy.observeConfigurationChange()
        }
        if shouldFailCapture {
          self.configurationReuseState.invalidate()
          failureHandler(.inputConfigurationChanged)
        }
      }

      engine.prepare()
      guard inputNode.outputFormat(forBus: 0).isEqual(inputFormat) else {
        throw AppleVoiceProcessingAudioError.inputConfigurationChanged
      }
      try engine.start()
      guard engine.isRunning else {
        throw AppleVoiceProcessingAudioError.engineDidNotStart
      }

      var didCommitStableStartedState = false
      for _ in 0..<4 {
        let observedRevision = configurationChangeLock.withLock {
          configurationChangePolicy.revision
        }
        guard inputNode.outputFormat(forBus: 0).isEqual(inputFormat) else {
          throw AppleVoiceProcessingAudioError.inputConfigurationChanged
        }
        didCommitStableStartedState = configurationChangeLock.withLock {
          configurationChangePolicy.completeStartValidation(
            ifRevisionMatches: observedRevision
          )
        }
        if didCommitStableStartedState { break }
      }
      guard didCommitStableStartedState else {
        throw AppleVoiceProcessingAudioError.inputConfigurationChanged
      }
    } catch {
      configurationReuseState.invalidate()
      tearDownEngine(preserveConfiguration: false)
      throw error
    }
  }

  func stop() {
    tearDownEngine(preserveConfiguration: configurationReuseState.isConfigured)
  }

  private func shouldReportDiagnostics(
    _ conversion: AppleVoiceProcessingCaptureConversion
  ) -> Bool {
    diagnosticsLock.withLock {
      let now = ProcessInfo.processInfo.systemUptime
      let isAudible = conversion.diagnostics.outputRMS >= 0.001
      guard
        conversion.shouldReportDiagnostics
          || (isAudible && now - lastDiagnosticsUptime >= 0.5)
      else {
        return false
      }
      lastDiagnosticsUptime = now
      return true
    }
  }

  private func tearDownEngine(preserveConfiguration: Bool) {
    tearDownLock.lock()
    defer { tearDownLock.unlock() }

    if let configurationChangeObserver {
      NotificationCenter.default.removeObserver(configurationChangeObserver)
      self.configurationChangeObserver = nil
    }
    configurationChangeLock.withLock {
      configurationChangePolicy = AppleVoiceProcessingConfigurationChangePolicy()
    }
    engine.stop()
    if isTapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      isTapInstalled = false
    }
    engine.reset()
    guard !preserveConfiguration else { return }

    configuredInputFormat = nil
    configurationReuseState.invalidate()
  }
}
