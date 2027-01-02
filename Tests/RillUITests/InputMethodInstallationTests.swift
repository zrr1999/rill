import AppKit
import RillInputMethodContracts
import RillTestSupport
import SwiftUI
import Testing
import XCTest

@testable import RillKnowledge
@testable import RillUI

@MainActor
final class InputMethodUpdatePromptTests: NativeAccessibilityTestCase {
  func testDesktopOnlyConfirmedUpdateOpensSettingsAfterDismissalAndAllowsRetry() async throws {
    guard try await requireAccessibilityDesktop() else { return }
    var learning = TypingVocabularyState()
    learning.suggestions = (1...1_000).map { count in
      TypingVocabularySuggestion(
        phrase: "Sample-\(count)-term", count: count, applications: ["com.apple.TextEdit"], lastSeen: .now)
    }
    let settings = UITestSettingsStore(storage: [
      .inputMethodLearning: String(decoding: try JSONEncoder().encode(learning), as: UTF8.self)
    ])
    let model = makeHarness(settingsStore: settings).model
    await model.waitForInitialVoiceConfiguration()
    model.voiceSetupPresentation = .dismissed
    let language = model.settings.language
    let window = desktopTestPanel(size: NSSize(width: 760, height: 640), style: [.resizable, .fullSizeContentView])
    window.setAccessibilityIdentifier("update-\(UUID().uuidString)")
    var attempts = 0
    var actual = InputMethodInstallationState.updateAvailable(installed: 2, bundled: 3)
    let directory = "/tmp/rill-update-\(UUID().uuidString.prefix(8))"
    model.installInputMethodFeature(
      privacy: { .defaults },
      install: { [weak window] source in
        XCTAssertNil(source)
        XCTAssertNil(window?.attachedSheet)
        attempts += 1
        if attempts == 1 { throw RimeProfileImportError.inputMethodRunning }
        actual = .enabled
      }, inspectInstallation: { actual }, bridgeDirectory: directory)
    let input = try XCTUnwrap(model.inputMethod)
    let view = NSHostingView(rootView: MainShellView(model: model))
    view.sizingOptions = []
    window.contentView = view
    window.makeKeyAndOrderFront(nil)
    addTeardownBlock { @MainActor in
      window.close()
      await input.shutdown()
      await model.recordWorkspace.shutdown()
      try FileManager.default.removeItem(atPath: directory)
    }

    await wait(window) { input.isReady }
    XCTAssertEqual(input.state.suggestions.count, 1_000)
    let later = L10n.inputMethod(.updateLater, language: language)
    await wait(window) { window.attachedSheet != nil && self.button(later, in: window) != nil }
    XCTAssertTrue(press(try XCTUnwrap(button(later, in: window))))
    await wait(window) { window.attachedSheet == nil }
    XCTAssertFalse(input.shouldPromptForUpdate)
    XCTAssertFalse(model.isShowingSettings)
    XCTAssertEqual(attempts, 0)

    // A sheet can return focus to the active app instead of the test runner.
    // Establish the next offer's key window independently of the dismissal.
    await present(window)
    actual = .updateAvailable(installed: 3, bundled: 4)
    input.refreshInstallationState()
    let title = L10n.inputMethod(.update, language: language)
    await wait(window) { window.attachedSheet != nil && self.button(title, in: window) != nil }
    let update = try XCTUnwrap(button(title, in: window))
    withObservationTracking {
      _ = model.isShowingSettings
    } onChange: {
      MainActor.assumeIsolated {
        XCTAssertNil(window.attachedSheet, "Settings must not rebuild the window under the update sheet")
      }
    }
    XCTAssertTrue(press(update))
    await wait(window) { window.attachedSheet == nil && input.error != nil && model.settingsNavigationRequest == nil }
    XCTAssertTrue(model.isShowingSettings)
    XCTAssertEqual(model.selectedSettingsPane, .input)
    XCTAssertEqual(attempts, 1)
    await wait(window) { self.accessibilityText(window).contains("Sample-1000-term") }
    let initial = accessibilityText(window)
    XCTAssertTrue(initial.contains("RillInputMethod"))
    XCTAssertFalse(initial.contains("Sample-1-term"), "Opening settings should not lay out the entire suggestion list")
    XCTAssertTrue(press(try XCTUnwrap(button(title, in: window))))
    await wait(window) { input.installationState == .enabled }
    XCTAssertEqual(attempts, 2)
    XCTAssertNil(input.error)
    XCTAssertNil(window.attachedSheet)

    // Scroll the long input form past the initially loaded suggestions.
    func scrollViews(in parent: NSView) -> [NSScrollView] {
      if let scroll = parent as? NSScrollView { return [scroll] }
      return parent.subviews.flatMap { scrollViews(in: $0) }
    }
    let form = try XCTUnwrap(
      scrollViews(in: view).max {
        ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
      })
    let document = try XCTUnwrap(form.documentView)
    await wait(window) {
      form.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.height - form.contentView.bounds.height))
      form.reflectScrolledClipView(form.contentView)
      return self.accessibilityText(window).contains("Sample-1-term")
    }
  }
}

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

  @Test func cancellationDrainsTheActiveUpdateAndAllowsRetry() async {
    var attempts = 0
    var actual = InputMethodInstallationState.updateAvailable(installed: 6, bundled: 7)
    let model = InputMethodFeatureModel(
      settings: UITestSettingsStore(), privacy: { .defaults }, confirmRule: { _, id in (id, true) }, revokeRule: { _ in },
      install: { _ in Issue.record("Component update must not enter the import path") },
      update: { update in
        attempts += 1
        if attempts == 1 {
          update.progress(.switchSource)
          try await Task.sleep(for: .seconds(30))
        }
        actual = .enabled
      }, inspectInstallation: { actual })
    let task = Task { await model.installInputMethod() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while model.updatePhase != .switchSource, ContinuousClock.now < deadline { await Task.yield() }
    #expect(model.updatePhase == .switchSource)
    await model.installInputMethod()
    model.cancelUpdate()
    await task.value
    #expect(attempts == 1 && model.error == nil && !model.isInstalling)
    #expect(!model.showsUpdateCompletion)
    await model.installInputMethod()
    #expect(attempts == 2 && model.showsUpdateCompletion)
    #expect(model.installationState == .enabled)
    await model.shutdown()
  }

  @Test func updateNotesOnlyIncludeChangesSinceTheInstalledBuild() {
    let warm = L10n.inputMethodChanges(from: 11, through: 12, language: .simplifiedChinese)
    #expect(warm.count == 1)
    #expect(warm.first?.contains("词库") == true)
    let pinyin = L10n.inputMethodChanges(from: 10, through: 11, language: .simplifiedChinese)
    #expect(pinyin.count == 1)
    #expect(pinyin.first?.contains("八股文") == true)
    let typing = L10n.inputMethodChanges(from: 9, through: 10, language: .simplifiedChinese)
    #expect(typing.count == 1)
    #expect(typing.first?.contains("切换输入框") == true)
    let directInput = L10n.inputMethodChanges(from: 8, through: 9, language: .simplifiedChinese)
    #expect(directInput.count == 1)
    #expect(directInput.first?.contains("候选词") == true)
    let capsLock = L10n.inputMethodChanges(from: 7, through: 8, language: .simplifiedChinese)
    #expect(capsLock.count == 1)
    #expect(capsLock.first?.contains("Caps Lock") == true)
    #expect(L10n.inputMethodChanges(from: 5, through: 6, language: .english).count == 1)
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

  @Test func signatureFailureLeavesTheUpdateAvailableAndIdentifiesTheCause() async throws {
    let model = InputMethodFeatureModel(
      settings: UITestSettingsStore(), privacy: { .defaults },
      confirmRule: { _, id in (id, true) }, revokeRule: { _ in },
      install: { _ in Issue.record("Do not repair or reimport the profile") },
      update: { _ in throw RimeProfileImportError.componentSignatureInvalid },
      inspectInstallation: { .updateAvailable(installed: 7, bundled: 8) })
    await model.installInputMethod()
    let error = try #require(model.error)
    #expect(error.string(for: .english).contains("signature"))
    #expect(error.string(for: .simplifiedChinese).contains("签名"))
    #expect(model.hasComponentUpdate)
    #expect(!model.isInstalling)
    #expect(!model.showsUpdateCompletion)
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
