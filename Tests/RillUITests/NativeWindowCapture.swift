import AppKit
import ScreenCaptureKit
import XCTest

@MainActor
func captureNativeWindow(_ window: NSWindow, to url: URL) async throws {
  guard CGPreflightScreenCaptureAccess() else {
    throw XCTSkip("Compositor evidence requires existing Screen Recording permission; no prompt was requested.")
  }
  // A locked compositor can leave ScreenCaptureKit suspended even after cancellation.
  // Only the waiting test writes the file, so a late frame cannot replace later evidence.
  let finished = XCTestExpectation(description: "Capture \(url.lastPathComponent)")
  let capture = Task { @MainActor in
    defer { finished.fulfill() }
    return try await nativeWindowPNG(window.sheetParent ?? window)
  }
  guard await XCTWaiter.fulfillment(of: [finished], timeout: 10) == .completed else {
    capture.cancel()
    throw NSError(
      domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT),
      userInfo: [NSLocalizedDescriptionKey: "ScreenCaptureKit did not return \(url.lastPathComponent). Run on an unlocked desktop."])
  }
  try await capture.value.write(to: url)
}

@MainActor
private func nativeWindowPNG(_ parent: NSWindow) async throws -> Data {
  let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
  try Task.checkCancellation()
  let ownWindow = try XCTUnwrap(
    content.windows.first {
      $0.windowID == CGWindowID(parent.windowNumber)
        && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
    })
  let configuration = SCStreamConfiguration()
  let scale = ProcessInfo.processInfo.environment["RILL_UI_SNAPSHOT_SCALE"].flatMap(Double.init) ?? parent.backingScaleFactor
  configuration.width = Int(parent.frame.width * scale)
  configuration.height = Int(parent.frame.height * scale)
  configuration.showsCursor = false
  configuration.capturesAudio = false
  configuration.ignoreShadowsSingleWindow = true
  configuration.includeChildWindows = true
  let image = try await SCScreenshotManager.captureImage(
    contentFilter: SCContentFilter(desktopIndependentWindow: ownWindow), configuration: configuration)
  return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
}
