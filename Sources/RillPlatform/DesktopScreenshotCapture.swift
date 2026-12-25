import AppKit
import Carbon
import ScreenCaptureKit

/// One full-resolution, in-memory frame for a user-initiated screenshot.
@MainActor
package final class DesktopScreenshotCapture {
  enum Failure: Error { case unavailable }

  struct Source: Equatable {
    let frame: CGRect
    let scale: CGFloat
    let foregroundPID: pid_t
    let sensitivePIDs: Set<pid_t>
  }

  package init() {}

  package func capture(displayID: CGDirectDisplayID, excludingApplications: Set<String>) async throws -> CGImage {
    let exclusions = ScreenCaptureExclusions(excludingApplications)
    return try await Self.capture(
      source: { Self.source(displayID: displayID, exclusions: exclusions) },
      prepare: {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw Failure.unavailable }
        let filter = SCContentFilter(display: display, excludingApplications: exclusions.applications(in: content), exceptingWindows: [])
        let configuration = try Self.configuration(size: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        return { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) }
      })
  }

  // The exclusion filter only knows about processes present at discovery time.
  // Discard the frame if the protected set, screen, or foreground changed.
  private static func source(displayID: CGDirectDisplayID, exclusions: ScreenCaptureExclusions) -> Source? {
    guard ScreenContextCapture.hasPermission, !IsSecureEventInputEnabled(),
      let screen = NSScreen.screens.first(where: { ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID }),
      let foreground = NSWorkspace.shared.frontmostApplication,
      let bundle = foreground.bundleIdentifier, !exclusions.isSensitive(bundle)
    else { return nil }
    let sensitivePIDs = NSWorkspace.shared.runningApplications.compactMap { application -> pid_t? in
      guard let id = application.bundleIdentifier, exclusions.isSensitive(id) else { return nil }
      return application.processIdentifier
    }
    return Source(
      frame: screen.frame, scale: screen.backingScaleFactor, foregroundPID: foreground.processIdentifier,
      sensitivePIDs: Set(sensitivePIDs))
  }

  static func capture(
    source: () -> Source?,
    prepare: () async throws -> @MainActor () async throws -> CGImage
  ) async throws -> CGImage {
    try Task.checkCancellation()
    guard let initial = source() else { throw Failure.unavailable }
    let takeImage = try await prepare()
    try Task.checkCancellation()
    guard source() == initial else { throw Failure.unavailable }
    let image = try await takeImage()
    try Task.checkCancellation()
    guard source() == initial else { throw Failure.unavailable }
    return image
  }

  static func configuration(size: CGSize, scale: CGFloat) throws -> SCStreamConfiguration {
    guard size.width > 0, size.height > 0, scale > 0,
      let width = Int(exactly: (size.width * scale).rounded()), width > 0,
      let height = Int(exactly: (size.height * scale).rounded()), height > 0
    else { throw Failure.unavailable }
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.showsCursor = false
    configuration.capturesAudio = false
    return configuration
  }
}
