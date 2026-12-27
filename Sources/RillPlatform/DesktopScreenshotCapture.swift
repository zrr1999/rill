import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One full-resolution, in-memory frame for a user-initiated screenshot.
@MainActor
package final class DesktopScreenshotCapture {
  package nonisolated static let fileType = UTType.png

  package static var isAvailable: Bool { DisplayCapture.isAvailable }

  package init() {}

  package func capture(displayID: CGDirectDisplayID, excludingApplications: Set<String>) async throws -> CGImage {
    try await DisplayCapture(excludingApplications).image(displayID: { displayID }) { _, filter in
      try Self.configuration(size: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
    }
  }

  static func configuration(size: CGSize, scale: CGFloat) throws -> SCStreamConfiguration {
    guard size.width > 0, size.height > 0, scale > 0,
      let width = Int(exactly: (size.width * scale).rounded()), width > 0,
      let height = Int(exactly: (size.height * scale).rounded()), height > 0
    else { throw DisplayCapture.Failure.unavailable }
    return DisplayCapture.configuration(width: width, height: height)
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
