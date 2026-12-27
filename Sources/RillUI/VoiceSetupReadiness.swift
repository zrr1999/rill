import Foundation
import RillCore

public enum VoiceSetupProviderReadiness: Sendable, Equatable {
  case loading
  case localPreparing(progress: Double)
  case localReady
  case localDisabled
  case localUnavailable(LocalSpeechAvailability)
  case localPreviouslyPrepared
  case localNeedsPreparation(downloadIfNeeded: Bool)
  case localPreparationFailed
  public var isReady: Bool {
    switch self {
    case .localReady:
      return true
    case .loading,
      .localDisabled,
      .localPreparing,
      .localUnavailable,
      .localPreviouslyPrepared,
      .localNeedsPreparation,
      .localPreparationFailed:
      return false
    }
  }
}

public enum VoiceSetupPrivacyReadiness: Sendable, Equatable {
  case loading
  case available(cloudConfirmationRequired: Bool)
  case unavailable

  public var isAvailable: Bool {
    if case .available = self {
      return true
    }
    return false
  }
}

public struct VoiceSetupReadiness: Sendable, Equatable {
  public var globalInput: GlobalInputCapability
  public var microphone: PermissionState
  public var accessibility: PermissionState
  public var accessibilityRequired: Bool
  public var preferredSpeechEngine: PreferredSpeechEngine
  public var provider: VoiceSetupProviderReadiness
  public var privacy: VoiceSetupPrivacyReadiness

  public init(
    globalInput: GlobalInputCapability,
    microphone: PermissionState,
    accessibility: PermissionState,
    accessibilityRequired: Bool,
    preferredSpeechEngine: PreferredSpeechEngine,
    provider: VoiceSetupProviderReadiness,
    privacy: VoiceSetupPrivacyReadiness
  ) {
    self.globalInput = globalInput
    self.microphone = microphone
    self.accessibility = accessibility
    self.accessibilityRequired = accessibilityRequired
    self.preferredSpeechEngine = preferredSpeechEngine
    self.provider = provider
    self.privacy = privacy
  }

  public var isComplete: Bool {
    globalInput.isAvailable
      && microphone == .granted
      && (!accessibilityRequired || accessibility == .granted)
      && provider.isReady
      && privacy.isAvailable
  }
}

extension AppModel {
  public var voiceSetupReadiness: VoiceSetupReadiness {
    VoiceSetupReadiness(
      globalInput: globalInputCapability,
      microphone: permissionSnapshot.microphone,
      accessibility: permissionSnapshot.accessibility,
      accessibilityRequired: (activeVoiceInputWorkflow.map { workflow in
        workflow.plan.output.actions.enumerated().contains { index, action in
          action.id == RecordActionID.focusedApplicationInsert && isWorkflowOutputEnabled(action, index: index, workflow: workflow)
        }
      } ?? false)
        || hasEnabledCursorLivePreview,
      preferredSpeechEngine: self.settings.preferredSpeechEngine,
      provider: voiceSetupProviderReadiness,
      privacy: voiceSetupPrivacyReadiness
    )
  }

  private var hasEnabledCursorLivePreview: Bool {
    workflowLibrary.workflows.contains { workflow in
      isWorkflowEnabled(workflow)
        && workflow.livePreviewIsEnabled
        && workflow.resolvedLivePreviewPlacement == .cursor
    }
  }

  private var voiceSetupProviderReadiness: VoiceSetupProviderReadiness {
    guard !settings.isLoading else { return .loading }

    guard localSpeechAvailability.isAvailable else {
      return .localUnavailable(localSpeechAvailability)
    }
    if !trustedLocalSpeechModels.isEmpty {
      return trustedModelPoolReadiness
    }
    switch self.voice.localSpeechPreparationState {
    case .preparing:
      return .localPreparing(progress: self.voice.localSpeechPreparationProgress)
    case .ready:
      return .localReady
    case .idle:
      if self.voice.localSpeechPreparationError != nil {
        return .localPreparationFailed
      }
      if hasRecordedPreparationForSelectedLocalModel {
        return .localPreviouslyPrepared
      }
      return .localNeedsPreparation(downloadIfNeeded: true)
    }
  }

  /// A disabled selection opts out of setup and cannot be used for practice.
  /// A downloaded, enabled model is ready even when it is not kept in memory.
  private var trustedModelPoolReadiness: VoiceSetupProviderReadiness {
    let selected = selectedTrustedLocalSpeechModelIdentifier
    if !selected.isEmpty, !settings.enabledSpeechModelIDs.contains(selected) {
      return .localDisabled
    }
    switch self.voice.localSpeechPreparationState {
    case .preparing:
      return .localPreparing(progress: self.voice.localSpeechPreparationProgress)
    case .ready, .idle:
      if self.voice.localSpeechPreparationError != nil {
        return .localPreparationFailed
      }
      if !selected.isEmpty,
        self.voice.localSpeechPreparedModelIdentifier == selected || self.voice.downloadedLocalSpeechModels.contains(selected)
      {
        return .localReady
      }
      return .localNeedsPreparation(downloadIfNeeded: true)
    }
  }

  private var voiceSetupPrivacyReadiness: VoiceSetupPrivacyReadiness {
    if settings.isLoadingPrivacySettings {
      return .loading
    }
    if settings.privacySettingsLoadError != nil {
      return .unavailable
    }
    return .available(
      cloudConfirmationRequired: settings.privacyPolicySettings.cloudConfirmationRequired
    )
  }

  private var hasRecordedPreparationForSelectedLocalModel: Bool {
    let selectedModel = self.settings.localSpeechModel.trimmingCharacters(in: .whitespacesAndNewlines)
    if selectedModel.isEmpty {
      return self.voice.downloadedLocalSpeechModels.contains {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
    }
    return self.voice.downloadedLocalSpeechModels.contains(selectedModel)
  }
}

public enum VoiceSetupPresentation { case waiting, presented, dismissed, complete }

extension AppModel {
  var shouldOfferVoiceSetup: Bool {
    let readiness = voiceSetupReadiness
    return voiceSetupPresentation != .waiting && readiness.provider != .localDisabled
      && (!readiness.isComplete || !didFinishVoiceSetup)
  }

  public func considerInitialVoiceSetup() {
    let readiness = voiceSetupReadiness
    if readiness.provider == .localDisabled {
      voiceSetupPresentation = .dismissed
      return
    }
    if !readiness.isComplete { voiceSetupPractice = VoiceSetupPractice() }
    guard voiceSetupPresentation == .waiting, readiness.globalInput != .checking,
      readiness.provider != .loading, readiness.privacy != .loading
    else { return }
    initialMicrophoneRequestPending = readiness.microphone == .unknown && activeVoiceInputWorkflow != nil
    voiceSetupPresentation = readiness.isComplete && didFinishVoiceSetup ? .complete : .presented
  }

  /// Wait for the setup sheet to be visible in the foreground. Reopening
  /// setup or returning from System Settings must not start another request.
  func requestInitialMicrophoneAccessIfNeeded(isActive: Bool) {
    guard isActive, initialMicrophoneRequestPending, voiceSetupPresentation == .presented else { return }
    initialMicrophoneRequestPending = false
    guard !hasBegunApplicationShutdown, permissionSnapshot.microphone == .unknown, activeVoiceInputWorkflow != nil else { return }
    requestMicrophonePermission()
  }

  func finishVoiceSetup() {
    guard voiceSetupReadiness.isComplete else { return }
    voiceSetupPresentation = .complete
    if !didFinishVoiceSetup {
      didFinishVoiceSetup = true
      persistStringSetting("true", for: .voiceSetupCompleted)
    }
  }
}
