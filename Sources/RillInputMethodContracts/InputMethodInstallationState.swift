public enum InputMethodInstallationState: Sendable, Equatable {
  case notInstalled
  case needsRepair
  case updateAvailable
  case registrationPending
  case registered
  case enabled
  case selected
}
