import AppKit
import XCTest

/// Host fixtures the same way as the desktop probe. The XCTest runner is not a foreground
/// application, so an ordinary window can be visible to accessibility without ever becoming key.
@MainActor
public func desktopTestPanel(size: NSSize, style: NSWindow.StyleMask = []) -> NSPanel {
  let panel = NSPanel(
    contentRect: NSRect(origin: .zero, size: size),
    styleMask: style.union([.titled, .nonactivatingPanel]), backing: .buffered, defer: false)
  panel.isReleasedWhenClosed = false
  return panel
}

/// Probe the desktop independently of the application under test, before it opens any windows.
@MainActor
public func requireInteractiveDesktop(file: StaticString = #filePath, line: UInt = #line) async throws
  -> Bool
{
  _ = NSApplication.shared
  let probe = desktopTestPanel(size: NSSize(width: 200, height: 100))
  defer { probe.orderOut(nil) }
  probe.makeKeyAndOrderFront(nil)
  let deadline = ContinuousClock.now.advanced(by: .seconds(1))
  while !probe.isKeyWindow, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  guard probe.isKeyWindow else {
    XCTFail(
      "Desktop test environment unavailable: a plain AppKit panel could not acquire keyboard focus. "
        + "Run mise exec -- scripts/test.sh --desktop-only in an unlocked interactive macOS session with no competing UI automation. "
        + "Desktop behavior was not verified; this is a failed prerequisite, not a skipped or passing test.",
      file: file, line: line)
    return false
  }
  return true
}
