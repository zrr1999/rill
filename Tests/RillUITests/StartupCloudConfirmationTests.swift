import AppKit
import RillCore
import RillPlatform
@testable import RillUI
import RillWorkflows
import SwiftUI
import XCTest

@MainActor
final class StartupCloudConfirmationTests: XCTestCase {
  private func launch(
    store: UITestSettingsStore = UITestSettingsStore(), files: any WorkflowFileStore = UITestWorkflowFileStore(),
    enableCleanup: Bool = true
  ) async throws -> AppModel {
    let workflows = try BuiltinWorkflowCatalog().manifest().workflows
    let model = makeHarness(
      workflows: workflows, settingsStore: store, workflowFileStore: files,
      credentialStore: UITestSecureCredentialStore(storage: [.openAIAPIKey: "test-key"]),
      settingsWriteDebounceDuration: .zero
    ).model
    await model.waitForInitialVoiceConfiguration()
    if enableCleanup {
      let cleanup = try XCTUnwrap(workflows.first { $0.titleKey == .smartCleanup })
      model.setWorkflowEnabled(true, for: cleanup.id)
      await model.flushPendingPersistenceWrites()
    }
    let models = model.languageModelSettingsSource
    var gate = PrivacyRunGate(
      settingsProvider: { .defaults },
      cloudConfirmationProvider: { _, _, _, _ in
        XCTFail("Startup must not ask on behalf of a run.")
        return false
      })
    gate.modelSnapshotProvider = { try models.snapshot(for: $0) }
    model.makeCloudTextConfirmation = gate.cloudTextConfirmation(for:)
    return model
  }

  func testMainWindowWaitsForForegroundAndVoiceSetupBeforeShowingCloudSheet() async throws {
    let model = try await launch()
    model.voiceSetupPresentation = .complete
    func shell(_ phase: ScenePhase) -> some View {
      MainShellView(model: model).environment(\.scenePhase, phase)
    }
    let window = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
      styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: shell(.background))
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    for _ in 0..<8 { await waitForMainRunLoopDefaultMode() }
    XCTAssertNil(model.startupCloudConfirmation)
    model.voiceSetupPresentation = .presented
    host.rootView = shell(.active)
    for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
    let setup = try XCTUnwrap(window.attachedSheet)
    XCTAssertNil(model.startupCloudConfirmation)
    model.voiceSetupPresentation = .complete
    for _ in 0..<100 where window.attachedSheet == nil || window.attachedSheet === setup {
      try await Task.sleep(for: .milliseconds(20))
    }
    let prompt = try XCTUnwrap(window.attachedSheet)
    XCTAssertFalse(prompt === setup)
    let request = try XCTUnwrap(model.startupCloudConfirmation)
    model.resolveStartupCloudConfirmation(request, remember: false)
    for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertNil(window.attachedSheet)
    await model.recordWorkspace.shutdown()
  }

  func testRememberedGrantSurvivesRelaunchAndRevocationRestoresConfirmation() async throws {
    let store = UITestSettingsStore()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = XDGWorkflowFileStore(configurationDirectoryURL: directory.appendingPathComponent("workflows"))
    let model = try await launch(store: store, files: files)
    model.considerStartupCloudConfirmation()
    XCTAssertNil(model.startupCloudConfirmation)
    model.voiceSetupPresentation = .presented
    model.considerStartupCloudConfirmation()
    XCTAssertNil(model.startupCloudConfirmation)
    model.voiceSetupPresentation = .complete
    model.considerStartupCloudConfirmation()
    let request = try XCTUnwrap(model.startupCloudConfirmation)
    XCTAssertEqual(request.authorization.workflowID, try BuiltinWorkflowCatalog().manifest().workflows.first { $0.titleKey == .smartCleanup }?.id)
    XCTAssertTrue(model.settings.privacyPolicySettings.cloudProcessingAuthorizations.isEmpty)
    model.resolveStartupCloudConfirmation(request, remember: true)
    XCTAssertNil(model.startupCloudConfirmation)
    XCTAssertTrue(model.settings.privacyPolicySettings.cloudConfirmationRequired)
    await model.flushPendingPersistenceWrites()

    let next = try await launch(store: store, files: files, enableCleanup: false)
    next.voiceSetupPresentation = .complete
    next.considerStartupCloudConfirmation()
    XCTAssertNil(next.startupCloudConfirmation)
    let workflow = try XCTUnwrap(next.executionWorkflows(for: .hotkey).first)
    let current = try XCTUnwrap(next.makeCloudTextConfirmation(workflow))
    let saved = try XCTUnwrap(next.privacySettingsSource.currentSettings().cloudProcessingAuthorizations.first)
    XCTAssertTrue(saved.hasSameScope(as: current.authorization))
    next.revokeCloudProcessingAuthorization(saved.id)
    next.considerStartupCloudConfirmation()
    XCTAssertNil(next.startupCloudConfirmation)
    XCTAssertTrue(try next.privacySettingsSource.currentSettings().cloudProcessingAuthorizations.isEmpty)
    await next.flushPendingPersistenceWrites()
    let revoked = try await launch(store: store, files: files, enableCleanup: false)
    revoked.voiceSetupPresentation = .complete
    revoked.considerStartupCloudConfirmation()
    XCTAssertNotNil(revoked.startupCloudConfirmation)
  }

  func testDeferralDoesNotGrantOrStackWithFnAndReactivation() async throws {
    let model = try await launch()
    let workflow = try XCTUnwrap(model.executionWorkflows(for: .hotkey).first)
    model.voiceSetupPresentation = .dismissed
    model.considerStartupCloudConfirmation()
    let request = try XCTUnwrap(model.startupCloudConfirmation)
    XCTAssertFalse(model.beginRunCloudConfirmation(for: workflow, isActive: true))
    model.resolveStartupCloudConfirmation(request, remember: false)
    model.considerStartupCloudConfirmation()
    XCTAssertNil(model.startupCloudConfirmation)
    XCTAssertTrue(model.beginRunCloudConfirmation(for: workflow, isActive: true))
    XCTAssertTrue(model.settings.privacyPolicySettings.cloudProcessingAuthorizations.isEmpty)
  }

  func testEarlyFnRequestAndChangedServiceCannotConsentToAnotherScope() async throws {
    let early = try await launch()
    let workflow = try XCTUnwrap(early.executionWorkflows(for: .hotkey).first)
    XCTAssertTrue(early.beginRunCloudConfirmation(for: workflow, isActive: false))
    early.voiceSetupPresentation = .complete
    early.considerStartupCloudConfirmation()
    XCTAssertNil(early.startupCloudConfirmation)

    let model = try await launch()
    model.voiceSetupPresentation = .complete
    model.considerStartupCloudConfirmation()
    let request = try XCTUnwrap(model.startupCloudConfirmation)
    model.setLanguageModelIdentifier("gpt-5.6-terra")
    model.resolveStartupCloudConfirmation(request, remember: true)
    XCTAssertTrue(model.settings.privacyPolicySettings.cloudProcessingAuthorizations.isEmpty)
    await model.flushPendingPersistenceWrites()
  }

  func testLocalWorkflowAndDisabledConfirmationDoNotPrompt() async throws {
    let local = try await launch(enableCleanup: false)
    local.voiceSetupPresentation = .complete
    local.considerStartupCloudConfirmation()
    XCTAssertNil(local.startupCloudConfirmation)
    let disabled = try await launch(store: UITestSettingsStore(storage: [.privacyCloudConfirmationRequired: "false"]))
    disabled.voiceSetupPresentation = .complete
    disabled.considerStartupCloudConfirmation()
    XCTAssertNil(disabled.startupCloudConfirmation)
  }
}
