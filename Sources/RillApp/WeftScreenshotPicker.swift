import AppKit
import RillPlatform

struct WeftScreenshotTarget: Equatable {
  let windowID: CGWindowID
  let pid: pid_t

  @MainActor static func current(on screen: NSScreen) -> Self? {
    guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.zrr1999.weft",
      WeftCaptureClient.isAvailable, let primary = NSScreen.screens.first,
      let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]]
    else { return nil }
    let point = NSEvent.mouseLocation
    guard screen.frame.contains(point) else { return nil }
    // Quartz uses a top-left origin on the primary display, also for negative secondary display coordinates.
    return frontWindow(in: windows, at: CGPoint(x: point.x, y: primary.frame.maxY - point.y), pid: app.processIdentifier)
  }

  static func frontWindow(in windows: [[String: Any]], at point: CGPoint, pid: pid_t) -> Self? {
    for window in windows {
      guard window[kCGWindowLayer as String] as? Int == 0,
        let bounds = window[kCGWindowBounds as String] as? [String: Any],
        let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.contains(point)
      else { continue }
      guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
        let windowID = window[kCGWindowNumber as String] as? CGWindowID, windowID != kCGNullWindowID
      else { return nil }
      return Self(windowID: windowID, pid: pid)
    }
    return nil
  }
}

@MainActor
protocol WebScreenshotPicking: AnyObject {
  func prepare(windowID: UInt32, expectedPID: Int32) async throws
  func begin() async throws -> CGImage
  func cancel()
}

extension WeftCaptureClient: WebScreenshotPicking {}

@MainActor
enum WeftScreenshotPicker {
  enum Result {
    case keepDesktop
    case cancelled
    case preview(CGImage)
  }

  /// Never expose both pickers at once. Only preparation errors can fall back to the frozen display.
  static func pick(
    _ target: WeftScreenshotTarget, using client: some WebScreenshotPicking,
    handoff: () -> Bool
  ) async -> Result {
    defer { client.cancel() }
    do {
      try await client.prepare(windowID: target.windowID, expectedPID: target.pid)
    } catch {
      return Task.isCancelled ? .cancelled : .keepDesktop
    }
    guard !Task.isCancelled, handoff() else { return .cancelled }
    do {
      let image = try await client.begin()
      try Task.checkCancellation()
      return .preview(image)
    } catch {
      return .cancelled
    }
  }
}
