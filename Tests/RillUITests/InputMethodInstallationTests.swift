import Foundation
import RillInputMethodContracts
import Testing

@testable import RillUI

@MainActor
struct InputMethodInstallationTests {
  @Test func updatePromptOnlyFollowsNewerComponentsAndRespectsLater() async {
    let settings = UITestSettingsStore()
    let app = makeHarness(settingsStore: settings).model
    await app.waitForInitialVoiceConfiguration()
    var actual = InputMethodInstallationState.notInstalled
    let input = InputMethodFeatureModel(
      settings: settings, privacy: { .defaults }, confirmRule: { _, id in (id, true) }, revokeRule: { _ in },
      install: { _ in Issue.record("No update should run after another process replaced the component") },
      inspectInstallation: { actual })
    app.inputMethod = input
    app.voiceSetupPresentation = .complete
    for state: InputMethodInstallationState in [.notInstalled, .needsRepair, .registered, .registrationPending, .enabled, .selected] {
      actual = state
      input.refreshInstallationState()
      #expect(!app.shouldPresentInputMethodUpdate)
    }
    actual = .updateAvailable(installed: 3, bundled: 4)
    input.refreshInstallationState()
    app.voiceSetupPresentation = .presented
    #expect(!app.shouldPresentInputMethodUpdate)
    app.voiceSetupPresentation = .dismissed
    #expect(app.shouldPresentInputMethodUpdate)
    input.remindOnNextLaunch()
    input.refreshInstallationState()
    #expect(!app.shouldPresentInputMethodUpdate)
    #expect(input.hasComponentUpdate)
    actual = .updateAvailable(installed: 3, bundled: 5)
    input.refreshInstallationState()
    #expect(app.shouldPresentInputMethodUpdate)
    actual = .enabled
    await input.installInputMethod()
    #expect(!input.hasComponentUpdate)
    #expect(!app.shouldPresentInputMethodUpdate)
    await input.shutdown()
    await app.recordWorkspace.shutdown()
  }

  @Test func updateNotesOnlyIncludeChangesSinceTheInstalledBuild() {
    let correction = L10n.inputMethodChanges(from: 4, through: 5, language: .simplifiedChinese)
    #expect(correction.count == 1)
    #expect(correction.first?.contains("回车") == true)
    #expect(L10n.inputMethodChanges(from: 3, through: 5, language: .english).count == 3)
    let notes = L10n.inputMethodChanges(from: 3, through: 4, language: .simplifiedChinese)
    #expect(notes.count == 2)
    #expect(notes.contains { $0.contains("词频") })
    #expect(notes.contains { $0.contains("OpenCC") })
    #expect(L10n.inputMethodChanges(from: 2, through: 4, language: .english).count == 3)
    #expect(L10n.inputMethodChanges(from: 2, through: 3, language: .english).count == 1)
    #expect(L10n.inputMethodChanges(from: 4, through: 4, language: .english).isEmpty)
  }

  @Test func reopeningAndReturningFromSystemSettingsReadActualInstallationState() async {
    var actual = InputMethodInstallationState.needsRepair
    let model = InputMethodFeatureModel(
      settings: UITestSettingsStore(), privacy: { .defaults },
      confirmRule: { _, id in (id, true) }, revokeRule: { _ in Issue.record("Installation state inspection unexpectedly revoked a rule") },
      install: { _ in Issue.record("Installation state inspection unexpectedly installed the input method") },
      inspectInstallation: { actual })
    #expect(model.installationState == .needsRepair)
    actual = .registrationPending
    model.refreshInstallationState()
    #expect(model.installationState == .registrationPending)
    actual = .enabled
    model.refreshInstallationState()
    #expect(model.installationState == .enabled)
    actual = .selected
    model.refreshInstallationState()
    #expect(model.installationState == .selected)
    await model.shutdown()
  }

  @Test func failedInstallationCanBeRepairedThenReflectsSystemActivation() async {
    var actual = InputMethodInstallationState.notInstalled
    var attempt = 0
    let model = InputMethodFeatureModel(
      settings: UITestSettingsStore(), privacy: { .defaults },
      confirmRule: { _, id in (id, true) }, revokeRule: { _ in Issue.record("Installation state inspection unexpectedly revoked a rule") },
      install: { _ in
        attempt += 1
        actual = attempt == 1 ? .needsRepair : .registered
        if attempt == 1 { throw CocoaError(.fileWriteUnknown) }
      }, inspectInstallation: { actual })
    await model.installInputMethod()
    #expect(model.installationState == .needsRepair)
    #expect(model.error != nil)
    #expect(model.status == nil)
    #expect(!model.isInstalling)
    await model.installInputMethod()
    #expect(model.installationState == .registered)
    #expect(model.error == nil)
    actual = .enabled
    model.refreshInstallationState()
    #expect(model.installationState == .enabled)
    #expect(model.error == nil)
    await model.shutdown()
  }
}
