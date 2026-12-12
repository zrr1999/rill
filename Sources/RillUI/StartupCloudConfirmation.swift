import RillCore
import RillWorkflows
import SwiftUI

extension AppModel {
  var canPresentStartupCloudConfirmation: Bool {
    !isApplicationShuttingDown && !settings.isLoading && !settings.isLoadingPrivacySettings
      && !isShowingSettings && !shouldPresentInputMethodUpdate
      && (voiceSetupPresentation == .complete || voiceSetupPresentation == .dismissed)
  }

  func considerStartupCloudConfirmation() {
    guard canPresentStartupCloudConfirmation, !didConsiderStartupCloudConfirmation else { return }
    didConsiderStartupCloudConfirmation = true
    startupCloudConfirmation = pendingFnCloudConfirmation()
  }

  private func pendingFnCloudConfirmation() -> CloudTextConfirmation? {
    let privacy = settings.privacyPolicySettings
    guard !isApplicationShuttingDown, settings.privacySettingsLoadError == nil, privacy.cloudConfirmationRequired
    else { return nil }
    let workflows = executionWorkflows(for: .hotkey)
    guard workflows.count == 1, let workflow = workflows.first,
      workflow.properties.gesture == PushToTalkGesture.fnHold.rawValue,
      let request = makeCloudTextConfirmation(workflow),
      !privacy.cloudProcessingAuthorizations.contains(where: { $0.hasSameScope(as: request.authorization) })
    else { return nil }
    return request
  }

  func resolveStartupCloudConfirmation(_ request: CloudTextConfirmation, remember: Bool) {
    guard startupCloudConfirmation?.id == request.id else { return }
    startupCloudConfirmation = nil
    guard remember, let current = pendingFnCloudConfirmation(),
      current.authorization.hasSameScope(as: request.authorization)
    else { return }
    grantCloudProcessingAuthorization(current.authorization)
  }

  /// Fn can arrive before the main window is active or while its sheet is open.
  /// Never stack a run alert over the same question or grant an unanswered request.
  public func beginRunCloudConfirmation(for workflow: WorkflowDefinition, isActive: Bool) -> Bool {
    guard workflow.properties.gesture == PushToTalkGesture.fnHold.rawValue else { return true }
    didConsiderStartupCloudConfirmation = true
    if startupCloudConfirmation != nil, isActive { return false }
    startupCloudConfirmation = nil
    return true
  }
}

struct StartupCloudConfirmationView: View {
  let request: CloudTextConfirmation
  let language: AppLanguage
  let resolve: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: RillSpacing.panel) {
      Label(L10n.cloudPrivacyTitle(language: language), systemImage: RillSystemSymbol.lockShield.rawValue)
        .font(.title2.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Text(
        L10n.cloudPrivacyStartup(
          workflowName: L10n.workflowName(request.workflow, language: language),
          host: request.serviceHost, language: language)
      )
      .fixedSize(horizontal: false, vertical: true)
      Text(L10n.catalogString("Localization.CloudPrivacy.Startup.Remember", language: language))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L10n.catalogString("Localization.CloudPrivacy.Startup.AskWhenRecording", language: language)) {
          resolve(false)
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("cloud-startup.ask-when-recording")
        Button(L10n.cloudPrivacyAllowAndRemember(language: language)) {
          resolve(true)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("cloud-startup.remember")
      }
    }
    .padding(RillSpacing.section)
    .frame(width: 440)
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityIdentifier("cloud-startup.confirmation")
  }
}
