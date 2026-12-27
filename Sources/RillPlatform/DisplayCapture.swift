import AppKit
import Carbon
import RillCore
import ScreenCaptureKit

/// A single filtered frame. The caller chooses the display and output resolution.
@MainActor
struct DisplayCapture {
  enum Failure: Error { case unavailable }

  struct Source: Equatable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat
    let foregroundPID: pid_t
    let sensitivePIDs: Set<pid_t>
  }

  typealias Application = (pid: pid_t, bundle: String?)
  private let identifiers: Set<String>

  init(_ applications: Set<String>) {
    identifiers = Set(applications.map(\.normalizedPrivacyIdentifier))
  }

  func isSensitive(_ bundleIdentifier: String) -> Bool {
    identifiers.contains(bundleIdentifier.normalizedPrivacyIdentifier)
  }

  // A protected foreground reported by either system is enough to refuse the frame.
  func excludes(pid: pid_t, bundle: String, source: Source) throws -> Bool {
    let protected = source.sensitivePIDs.contains(pid) || isSensitive(bundle)
    guard !protected || pid != source.foregroundPID else { throw Failure.unavailable }
    return protected || pid == ProcessInfo.processInfo.processIdentifier
  }

  // Workspace may update its foreground and running lists at different times.
  // Refuse a frame if either identifies the foreground process as sensitive.
  func sensitivePIDs(foreground: Application, running: some Sequence<Application>) -> Set<pid_t>? {
    guard let bundle = foreground.bundle?.normalizedPrivacyIdentifier, !bundle.isEmpty,
      !identifiers.contains(bundle)
    else { return nil }
    var sensitive: Set<pid_t> = []
    for app in running {
      guard let id = app.bundle, isSensitive(id) else { continue }
      guard app.pid != foreground.pid else { return nil }
      sensitive.insert(app.pid)
    }
    return sensitive
  }

  static func configuration(width: Int, height: Int) -> SCStreamConfiguration {
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.showsCursor = false
    configuration.capturesAudio = false
    return configuration
  }

  static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

  static var isAvailable: Bool { hasPermission && !IsSecureEventInputEnabled() }

  func image(
    displayID: () async -> CGDirectDisplayID?,
    configuration: (SCDisplay, SCContentFilter) throws -> SCStreamConfiguration
  ) async throws -> CGImage {
    try await Self.capture(
      source: {
        guard let id = await displayID() else { return nil }
        return source(displayID: id)
      },
      prepare: { initial in
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == initial.displayID }) else {
          throw Failure.unavailable
        }
        let excluded = try content.applications.filter {
          try excludes(pid: $0.processID, bundle: $0.bundleIdentifier, source: initial)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let settings = try configuration(display, filter)
        return { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: settings) }
      })
  }

  private func source(displayID: CGDirectDisplayID) -> Source? {
    guard Self.isAvailable,
      let screen = NSScreen.screens.first(where: { ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID }),
      let foreground = NSWorkspace.shared.frontmostApplication,
      let sensitivePIDs = sensitivePIDs(
        foreground: (foreground.processIdentifier, foreground.bundleIdentifier),
        running: NSWorkspace.shared.runningApplications.lazy.map { (pid: $0.processIdentifier, bundle: $0.bundleIdentifier) })
    else { return nil }
    return Source(
      displayID: displayID, frame: screen.frame, scale: screen.backingScaleFactor, foregroundPID: foreground.processIdentifier,
      sensitivePIDs: sensitivePIDs)
  }

  // The filter only knows about processes present at discovery. Both screenshot
  // paths must reject a changed source before rendering or returning the frame.
  static func capture(
    source: () async -> Source?,
    prepare: (Source) async throws -> @MainActor () async throws -> CGImage
  ) async throws -> CGImage {
    func current() async throws -> Source {
      try Task.checkCancellation()
      let snapshot = await source()
      try Task.checkCancellation()
      guard let snapshot else { throw Failure.unavailable }
      return snapshot
    }

    let initial = try await current()
    let render = try await prepare(initial)
    guard try await current() == initial else { throw Failure.unavailable }
    let image = try await render()
    guard try await current() == initial else { throw Failure.unavailable }
    return image
  }
}
