import Carbon
import Foundation
import RillInputMethodContracts
import Testing

@testable import RillPlatform

@MainActor
struct InputMethodRegistrationTests {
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
