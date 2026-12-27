import AppKit
import Carbon
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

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

  package nonisolated static let fileType = UTType.png

  package static var isAvailable: Bool {
    ScreenContextCapture.hasPermission && !IsSecureEventInputEnabled()
  }

  package init() {}

  package func capture(displayID: CGDirectDisplayID, excludingApplications: Set<String>) async throws -> CGImage {
    let exclusions = ScreenCaptureExclusions(excludingApplications)
    return try await Self.capture(
      source: { Self.source(displayID: displayID, exclusions: exclusions) },
      prepare: { protectedPIDs in
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw Failure.unavailable }
        let excluded = exclusions.applications(in: content, protecting: protectedPIDs)
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let configuration = try Self.configuration(size: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        return { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) }
      })
  }

  // The exclusion filter only knows about processes present at discovery time.
  // Discard the frame if the protected set, screen, or foreground changed.
  private static func source(displayID: CGDirectDisplayID, exclusions: ScreenCaptureExclusions) -> Source? {
    guard isAvailable,
      let screen = NSScreen.screens.first(where: { ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID }),
      let foreground = NSWorkspace.shared.frontmostApplication,
      let sensitivePIDs = exclusions.sensitivePIDs(
        foreground: (foreground.processIdentifier, foreground.bundleIdentifier),
        running: NSWorkspace.shared.runningApplications.lazy.map { (pid: $0.processIdentifier, bundle: $0.bundleIdentifier) })
    else { return nil }
    return Source(
      frame: screen.frame, scale: screen.backingScaleFactor, foregroundPID: foreground.processIdentifier,
      sensitivePIDs: sensitivePIDs)
  }

  static func capture(
    source: () -> Source?,
    prepare: (Set<pid_t>) async throws -> @MainActor () async throws -> CGImage
  ) async throws -> CGImage {
    try Task.checkCancellation()
    guard let initial = source() else { throw Failure.unavailable }
    let takeImage = try await prepare(initial.sensitivePIDs)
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

  @concurrent package nonisolated static func png(_ image: CGImage) async throws -> Data {
    try Task.checkCancellation()
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, fileType.identifier as CFString, 1, nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    try Task.checkCancellation()
    return bytes as Data
  }
}
