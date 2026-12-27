import Foundation

/// Only the daily app owns the existing data and credential namespaces.
/// Unbundled SwiftPM runs and development apps use a separate profile.
public enum RillProfile: String, Sendable {
  case daily = "dev.zrr.Rill"
  case development = "dev.zrr.Rill.Dev"

  package static let current = RillProfile(bundleIdentifier: Bundle.main.bundleIdentifier)

  public init(bundleIdentifier: String?) {
    self = bundleIdentifier == Self.daily.rawValue ? .daily : .development
  }

  // Startup deletes abandoned recognition and recovery files immediately.
  // The other app can be running and still using its own files.
  private var audioPrefix: String { self == .daily ? "rill-" : "rill-dev-" }
  package var recognitionPrefix: String { audioPrefix + "recognition-" }
  package var recoveryPrefix: String { audioPrefix + "recovery-" }

  public var supportDirectoryName: String { self == .daily ? "Rill" : "Rill Dev" }
  public var credentialService: String { rawValue + ".credentials" }
  public var dataKeyService: String { rawValue + ".local-data-protection" }
}
