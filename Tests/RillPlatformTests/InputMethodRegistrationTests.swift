import Carbon
import Foundation
import RillInputMethodContracts
import Testing

@testable import RillPlatform

@MainActor
struct InputMethodRegistrationTests {
  @Test func updateDetectionUsesComponentBuildAndRereadsTheInstallation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = root.appendingPathComponent("Installed.app")
    let helper = root.appendingPathComponent("Bundled.app")
    let profile = root.appendingPathComponent("Profile")
    let installer = RimeProfileInstaller(helperBundle: helper, dataDirectory: profile, application: app)
    func component(_ url: URL, _ build: String) throws {
      let contents = url.appendingPathComponent("Contents")
      let binary = contents.appendingPathComponent("MacOS/RillInputMethod")
      try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: binary)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
      let info = ["CFBundleVersion": build, "CFBundleShortVersionString": "0.1.0", "CFBundleIdentifier": InputMethodPaths.bundleIdentifier]
      try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    }
    try component(helper, "10")
    #expect(installer.installationState() == .notInstalled)
    try component(app, "9")
    #expect(installer.installationState() == .needsRepair)
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    #expect(installer.installationState() == .updateAvailable)
    try component(app, "10")
    #expect(installer.installationState() == InputMethodRegistration.state())
    try component(app, "11")
    #expect(installer.installationState() == InputMethodRegistration.state())
    try component(app, "invalid")
    #expect(installer.installationState() == .needsRepair)
  }

  @Test(arguments: [false, true], [false, true])
  func selectionRequiresBothParentAndModeEnabled(parent: Bool, mode: Bool) {
    for selected in [false, true] {
      let state = InputMethodRegistration.state(parentEnabled: parent, modeEnabled: mode, modeSelected: selected)
      #expect((state != .registered) == (parent && mode))
      #expect((state == .selected) == (parent && mode && selected))
    }
  }

  @Test func successfulRegistrationWithNoSelectableSourceIsAnError() {
    #expect(throws: InputMethodRegistrationError.self) {
      try InputMethodRegistration.register(
        URL(fileURLWithPath: "/test/RillInputMethod.app"),
        registerSource: { _ in noErr }, queryState: { .registrationPending })
    }
  }

  @Test func failedRegistrationDoesNotTrustAnOldSource() {
    #expect(throws: InputMethodRegistrationError.self) {
      try InputMethodRegistration.register(
        URL(fileURLWithPath: "/test/RillInputMethod.app"),
        registerSource: { _ in OSStatus(paramErr) }, queryState: { .enabled })
    }
  }

  @Test(arguments: [InputMethodInstallationState.registered, .enabled, .selected])
  func actualSelectableSourceCompletesRegistration(state: InputMethodInstallationState) throws {
    try InputMethodRegistration.register(
      URL(fileURLWithPath: "/test/RillInputMethod.app"),
      registerSource: { _ in noErr }, queryState: { state })
  }
}
