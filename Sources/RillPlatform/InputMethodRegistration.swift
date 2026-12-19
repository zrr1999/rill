import Carbon
import Foundation
import RillInputMethodContracts

@MainActor
enum InputMethodRegistration {
  static var isSwitchedAway: Bool {
    guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
    return InputMethodUpdate.isSwitchedAway(
      sourceID: property(current, kTISPropertyInputSourceID) as? String,
      bundleID: property(current, kTISPropertyBundleID) as? String)
  }

  static func state() -> InputMethodInstallationState {
    let sources = sources()
    guard
      let parent = sources.first(where: {
        property($0, kTISPropertyInputSourceID) as? String == InputMethodPaths.bundleIdentifier
      }),
      let mode = sources.first(where: {
        property($0, kTISPropertyInputSourceID) as? String == InputMethodPaths.inputSourceIdentifier
          && property($0, kTISPropertyInputSourceIsSelectCapable) as? Bool == true
      })
    else { return .registrationPending }
    return state(
      parentEnabled: property(parent, kTISPropertyInputSourceIsEnabled) as? Bool == true,
      modeEnabled: property(mode, kTISPropertyInputSourceIsEnabled) as? Bool == true,
      modeSelected: property(mode, kTISPropertyInputSourceIsSelected) as? Bool == true)
  }

  static func state(
    parentEnabled: Bool, modeEnabled: Bool, modeSelected: Bool
  ) -> InputMethodInstallationState {
    // A default-enabled mode is not available until its parent method is enabled.
    guard parentEnabled, modeEnabled else { return .registered }
    return modeSelected ? .selected : .enabled
  }

  static func register(
    _ application: URL,
    registerSource: (URL) -> OSStatus = { TISRegisterInputSource($0 as CFURL) },
    queryState: () -> InputMethodInstallationState = { state() }
  ) throws {
    let result = registerSource(application)
    guard result == noErr else { throw InputMethodRegistrationError.registrationFailed(result) }
    switch queryState() {
    case .registered, .enabled, .selected: break
    case .notInstalled, .needsRepair, .updateAvailable, .registrationPending:
      throw InputMethodRegistrationError.unavailable
    }
  }

  private static func sources() -> [TISInputSource] {
    let filter = [kTISPropertyBundleID as String: InputMethodPaths.bundleIdentifier] as CFDictionary
    return TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] ?? []
  }

  private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
    guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
  }
}
