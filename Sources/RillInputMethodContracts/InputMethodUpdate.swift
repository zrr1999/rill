import Darwin
import Foundation

public enum InputMethodUpdatePhase: Sendable {
  case preparing, switchSource, manualExit, waitingForExit, replacing
}

public struct InputMethodUpdate: Sendable {
  public let offer: InputMethodInstallationState
  public let requestExit: @MainActor @Sendable (pid_t) -> Bool
  public let progress: @MainActor @Sendable (InputMethodUpdatePhase) -> Void

  public init(
    offer: InputMethodInstallationState,
    requestExit: @escaping @MainActor @Sendable (pid_t) -> Bool,
    progress: @escaping @MainActor @Sendable (InputMethodUpdatePhase) -> Void
  ) {
    self.offer = offer
    self.requestExit = requestExit
    self.progress = progress
  }

  /// A missing source is not evidence that an input method is idle.
  public static func isSwitchedAway(sourceID: String?, bundleID: String?) -> Bool {
    guard let sourceID, !sourceID.isEmpty else { return false }
    return ![InputMethodPaths.bundleIdentifier, InputMethodPaths.legacyBundleIdentifier].contains {
      sourceID == $0 || sourceID.hasPrefix($0 + ".") || bundleID == $0
    }
  }
}

/// The updating host and both engine entry points serialize startup and exchange, never the wait for quit.
public enum RimeEngineLock: String, Sendable {
  case startup = ".rill-engine-start.lock"
  case engine = "engine.lock"

  public func acquire(in profile: URL) throws -> Int32 {
    let fd = open(profile.appendingPathComponent(rawValue).path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw RimeProfileImportError.deploymentFailed }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      throw RimeProfileImportError.installationBusy
    }
    return fd
  }

  /// A child may inherit the open file description until exec, even with O_CLOEXEC.
  public static func release(_ descriptor: Int32) {
    _ = flock(descriptor, LOCK_UN)
    close(descriptor)
  }
}
