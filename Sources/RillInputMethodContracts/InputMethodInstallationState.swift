public enum InputMethodInstallationState: Sendable, Equatable {
  case notInstalled
  case needsRepair
  case updateAvailable(installed: UInt, bundled: UInt)
  case registrationPending
  case registered
  case enabled
  case selected
}
