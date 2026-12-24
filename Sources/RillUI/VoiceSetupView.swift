import AppKit
import SwiftUI
import RillCore

public struct VoiceSetupView: View {
  @Environment(\.scenePhase) private var scenePhase
  @Bindable private var model: AppModel
  @State private var guide = VoiceSetupPermissionGuide()

  public init(model: AppModel) { self.model = model }

  public var body: some View {
    VStack(alignment: .leading, spacing: RillSpacing.panel) {
      ViewThatFits(in: .vertical) {
        setupContent.fixedSize(horizontal: false, vertical: true)
        ScrollView { setupContent }
      }
      .frame(maxHeight: 380)
      HStack {
        Spacer()
        if model.voiceSetupReadiness.isComplete {
          Button(L10n.surface(.done, language: model.settings.language)) {
            model.finishVoiceSetup()
          }.keyboardShortcut(.defaultAction)
        } else {
          Button(L10n.surface(.setUpLater, language: model.settings.language)) {
            model.voiceSetupPresentation = .dismissed
          }.keyboardShortcut(.cancelAction)
        }
      }
    }
    .padding(RillSpacing.section)
    .frame(minWidth: 380, idealWidth: 490, maxWidth: 560)
    .fixedSize(horizontal: false, vertical: true)
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { note in
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        guide.applicationActivated(app)
      }
    }
    .onChange(of: scenePhase, initial: true) { _, phase in
      model.requestInitialMicrophoneAccessIfNeeded(isActive: phase == .active)
    }
    .onChange(of: model.voiceSetupReadiness) { _, readiness in guide.update(readiness) }
    .onDisappear { guide.close() }
  }

  private var setupContent: some View {
    let readiness = model.voiceSetupReadiness
    return VStack(alignment: .leading, spacing: RillSpacing.panel) {
      Label(
        L10n.text(readiness.isComplete ? .voiceSetupPracticeTitle : .voiceSetupTitle, language: model.settings.language),
        systemImage: (readiness.isComplete ? RillSystemSymbol.waveformBadgeMic : .checklist).rawValue
      )
      .font(.title2.weight(.semibold))
      .accessibilityAddTraits(.isHeader)

      if readiness.isComplete {
        practiceContent
      } else {
        Text(L10n.text(.voiceSetupDescription, language: model.settings.language))
          .foregroundStyle(.secondary)
        setupPermissionRows(readiness)
        providerSetupRows(readiness.provider)
        privacySetupRows(readiness)
      }
      if readiness.provider.isReady, !model.didFinishVoiceSetup, !model.trustedLocalSpeechModels.isEmpty {
        residencyChoice
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .rillCard(.prominent)
  }

  private var residencyChoice: some View {
    let language = model.settings.language
    let selected = model.selectedTrustedLocalSpeechModelIdentifier
    return Toggle(
      isOn: Binding(
        get: { model.settings.residentSpeechModelIDs.contains(selected) },
        set: { model.setSpeechModelResident(selected, resident: $0) }
      )
    ) {
      Text(L10n.text(.voiceSetupKeepResident, language: language))
      Text(L10n.text(.voiceSetupResidencyDetail, language: language))
    }
    .toggleStyle(.checkbox)
    .disabled(!model.settings.canMutateScalarSettings(in: .localSpeech))
    .accessibilityIdentifier("voice-setup.keep-resident")
    .alert(
      L10n.settingsText(.settingsResidentMemoryWarning, language: language),
      isPresented: Binding(
        get: { model.pendingResidentSpeechModelBudget != nil },
        set: { if !$0 { model.cancelPendingResidentSpeechModels() } }
      ), presenting: model.pendingResidentSpeechModelBudget
    ) { _ in
      Button(L10n.settingsText(.settingsEnableAnyway, language: language)) { model.confirmPendingResidentSpeechModels() }
      Button(L10n.recordText(.cancel, language: language), role: .cancel) { model.cancelPendingResidentSpeechModels() }
    } message: { budget in
      Text(
        L10n.settingsResidentMemoryBudget(
          estimatedGigabytes: Double(budget.estimatedPeakByteCount) / 1_073_741_824,
          estimatedFractionPercent: budget.estimatedFraction * 100,
          modelList: budget.models.map(\.id).joined(separator: ", "),
          language: language
        ))
    }
  }

  @ViewBuilder
  private var practiceContent: some View {
    let language = model.settings.language
    switch model.voiceSetupPractice.phase {
    case .ready:
      Text(L10n.text(.voiceSetupPracticePrompt, language: language))
      sampleText(L10n.text(.voiceSetupPracticeSample, language: language))
    case .recording:
      Label(L10n.text(.voiceSetupPracticeRecording, language: language), systemImage: RillSystemSymbol.micFill.rawValue)
    case .processing:
      HStack {
        ProgressView().controlSize(.small)
        Text(L10n.text(.voiceSetupPracticeProcessing, language: language))
      }
    case .result(let text):
      Label(L10n.text(.voiceSetupPracticeResult, language: language), systemImage: RillSystemSymbol.checkmarkCircleFill.rawValue)
        .foregroundStyle(.secondary)
      sampleText(text).textSelection(.enabled)
        .accessibilityIdentifier("voice-setup.transcript")
      Text(L10n.text(.voiceSetupTryAgain, language: language)).foregroundStyle(.secondary)
    case .retry:
      Text(L10n.text(.voiceSetupPracticeRetry, language: language))
    }
  }

  private func sampleText(_ text: String) -> some View {
    Text(verbatim: text)
      .font(.title3)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(RillSpacing.panel)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: RillRadius.row))
  }

  @ViewBuilder
  private func setupPermissionRows(_ readiness: VoiceSetupReadiness) -> some View {
    permissionSetupRow(
      title: L10n.text(.microphone, language: model.settings.language),
      state: readiness.microphone,
      neededDetail: .voiceSetupMicrophoneNeeded, readyDetail: .voiceSetupMicrophoneReady,
      requestAction: model.requestMicrophonePermission,
      openSettingsAction: { showGuide(.microphone, action: model.openMicrophoneSettings) }
    )
    globalInputSetupRow(readiness.globalInput)
    if readiness.accessibilityRequired {
      permissionSetupRow(
        title: L10n.text(VoiceSetupPermissionPane.accessibility.title, language: model.settings.language),
        state: readiness.accessibility,
        neededDetail: .voiceSetupAccessibilityNeeded, readyDetail: .voiceSetupAccessibilityReady,
        requestAction: { showAccessibilityGuide() },
        openSettingsAction: { showAccessibilityGuide() }
      )
    }
  }

  private func showGuide(_ pane: VoiceSetupPermissionPane, action: () -> Void) {
    guide.prepare(pane, language: model.settings.language)
    action()
  }

  private func showAccessibilityGuide() {
    showGuide(.accessibility) {
      model.requestAccessibilityPermission()
      model.openAccessibilitySettings()
    }
  }

  @ViewBuilder
  private func globalInputSetupRow(_ capability: GlobalInputCapability) -> some View {
    let title = L10n.text(.voiceSetupInputMonitoring, language: model.settings.language)
    switch capability {
    case .checking:
      setupRow(
        title: title,
        detail: .voiceSetupGlobalInputChecking,
        symbol: RillSystemSymbol.hourglass.rawValue,
        color: .secondary
      )
    case .available:
      setupRow(
        title: title,
        detail: .voiceSetupGlobalInputReady,
        symbol: RillSystemSymbol.checkmarkCircleFill.rawValue,
        color: .green
      )
    case .permissionRequired:
      setupRow(
        title: title,
        detail: .voiceSetupGlobalInputPermissionNeeded,
        symbol: RillSystemSymbol.exclamationmarkCircleFill.rawValue,
        color: .orange,
        actionTitle: L10n.text(.requestAccess, language: model.settings.language),
        actionIdentifier: "stream.global-input.request",
        action: { showGuide(.inputMonitoring, action: model.requestGlobalInputPermission) }
      )
    case .installationFailed:
      setupRow(
        title: title,
        detail: .voiceSetupGlobalInputInstallationFailed,
        symbol: RillSystemSymbol.xmarkCircleFill.rawValue,
        color: .red,
        actionTitle: L10n.text(.retryGlobalInput, language: model.settings.language),
        actionIdentifier: "stream.global-input.retry",
        action: model.retryGlobalInputInstallation
      )
    }
  }

  @ViewBuilder
  private func permissionSetupRow(
    title: String,
    state: PermissionState,
    neededDetail: L10n.InterfaceKey,
    readyDetail: L10n.InterfaceKey,
    requestAction: @escaping () -> Void,
    openSettingsAction: @escaping () -> Void
  ) -> some View {
    if state == .granted {
      setupRow(title: title, detail: readyDetail, symbol: RillSystemSymbol.checkmarkCircleFill.rawValue, color: .green)
    } else if state == .unknown {
      setupRow(
        title: title,
        detail: neededDetail,
        symbol: RillSystemSymbol.exclamationmarkCircleFill.rawValue,
        color: .orange,
        actionTitle: L10n.text(.requestAccess, language: model.settings.language),
        action: requestAction
      )
    } else {
      setupRow(
        title: title,
        detail: neededDetail,
        symbol: RillSystemSymbol.xmarkCircleFill.rawValue,
        color: .red,
        actionTitle: L10n.text(.openSettings, language: model.settings.language),
        action: openSettingsAction
      )
    }
  }

  @ViewBuilder
  private func providerSetupRows(_ state: VoiceSetupProviderReadiness) -> some View {
    switch state {
    case .loading:
      setupRow(
        title: L10n.text(.settingsSpeechEngine, language: model.settings.language),
        detail: .voiceSetupLoading,
        symbol: RillSystemSymbol.hourglass.rawValue,
        color: .secondary
      )
    case .localDisabled:
      EmptyView()
    case .localPreparing(let progress):
      VStack(alignment: .leading, spacing: 6) {
        setupRow(
          title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
          detail: .voiceSetupLocalPreparing,
          symbol: RillSystemSymbol.arrowDownCircleFill.rawValue,
          color: .blue
        )
        ProgressView(value: progress, total: 1)
          .controlSize(.small)
      }
    case .localReady:
      setupRow(
        title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
        detail: .voiceSetupLocalReady,
        symbol: RillSystemSymbol.checkmarkCircleFill.rawValue,
        color: .green
      )
    case .localUnavailable(let availability):
      setupRow(
        title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
        detail: availability == .architectureUnsupported
          ? .voiceSetupLocalArchitectureUnsupported
          : .voiceSetupLocalTrustMaterialUnavailable,
        symbol: RillSystemSymbol.exclamationmarkTriangleFill.rawValue,
        color: .red,
        actionTitle: L10n.text(.openSettings, language: model.settings.language),
        actionIdentifier: "stream.local-speech.open-settings",
        action: { model.showSettings(.speech) }
      )
    case .localPreviouslyPrepared:
      setupRow(
        title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
        detail: .voiceSetupLocalPreviouslyPrepared,
        symbol: RillSystemSymbol.questionmarkCircleFill.rawValue,
        color: .orange,
        actionTitle: L10n.text(.voiceSetupPrepareModel, language: model.settings.language),
        action: model.prepareLocalSpeechModel
      )
    case .localNeedsPreparation(let downloadIfNeeded):
      setupRow(
        title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
        detail: downloadIfNeeded ? .voiceSetupLocalWillDownload : .voiceSetupLocalNeedsPreparation,
        symbol: RillSystemSymbol.arrowDownCircleFill.rawValue,
        color: .orange,
        actionTitle: L10n.text(.voiceSetupPrepareModel, language: model.settings.language),
        action: model.prepareLocalSpeechModel
      )
    case .localPreparationFailed:
      setupRow(
        title: L10n.text(.settingsLocalSpeech, language: model.settings.language),
        detail: .voiceSetupLocalFailed,
        symbol: RillSystemSymbol.xmarkCircleFill.rawValue,
        color: .red,
        actionTitle: L10n.text(.openSettings, language: model.settings.language),
        actionIdentifier: "stream.local-speech.open-settings",
        action: { model.showSettings(.speech) }
      )
    }
  }

  @ViewBuilder
  private func privacySetupRows(_ readiness: VoiceSetupReadiness) -> some View {
    switch readiness.privacy {
    case .loading:
      setupRow(
        title: L10n.text(.permissions, language: model.settings.language),
        detail: .voiceSetupPrivacyLoading,
        symbol: RillSystemSymbol.lockCircle.rawValue,
        color: .secondary
      )
    case .unavailable:
      setupRow(
        title: L10n.text(.permissions, language: model.settings.language),
        detail: .voiceSetupPrivacyUnavailable,
        symbol: RillSystemSymbol.lockTrianglebadgeExclamationmark.rawValue,
        color: .red,
        actionTitle: L10n.text(.openSettings, language: model.settings.language),
        actionIdentifier: "stream.privacy.open-settings",
        action: { model.showSettings(.privacy) }
      )
    case .available:
      EmptyView()
    }
  }

  private func setupRow(
    title: String,
    detail: L10n.InterfaceKey,
    symbol: String,
    color: Color,
    actionTitle: String? = nil,
    actionIdentifier: String? = nil,
    action: (() -> Void)? = nil
  ) -> some View {
    HStack(alignment: .center, spacing: 12) {
      Image(systemName: symbol)
        .foregroundStyle(color)
        .frame(width: 20)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.subheadline.weight(.medium))
        Text(L10n.text(detail, language: model.settings.language))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 12)
      if let actionTitle, let action {
        // Only stamp an identifier when one is provided; an empty
        // identifier is worse than none for accessibility queries.
        if let actionIdentifier {
          Button(actionTitle, action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier(actionIdentifier)
        } else {
          Button(actionTitle, action: action)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
      }
    }
  }
}
