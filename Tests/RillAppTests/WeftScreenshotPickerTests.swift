import AppKit
import XCTest
@testable import RillApp

@MainActor
private final class TestPagePicker: WebScreenshotPicking {
  var steps: [String] = []
  var rejectPrepare = false
  var reply: CGImage?

  func prepare(windowID: UInt32, expectedPID: Int32) async throws {
    steps.append("prepare \(windowID) \(expectedPID)")
    if rejectPrepare { throw POSIXError(.ENOTCONN) }
  }
  func begin() async throws -> CGImage {
    steps.append("begin")
    guard let reply else { throw POSIXError(.EPIPE) }
    return reply
  }
  func cancel() { steps.append("close") }
}

@MainActor
final class WeftScreenshotPickerTests: XCTestCase {
  private let target = WeftScreenshotTarget(windowID: 77, pid: 42)

  func testPointerUsesFrontWindowAtNegativeCoordinatesAndSkipsFloatingOverlay() {
    func window(_ pid: pid_t, layer: Int) -> [String: Any] {
      [
        kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: pid,
        kCGWindowNumber as String: CGWindowID(77),
        kCGWindowBounds as String: CGRect(x: -100, y: 20, width: 200, height: 100).dictionaryRepresentation,
      ]
    }
    let point = CGPoint(x: -40, y: 30)
    var windows = [window(99, layer: 10), window(42, layer: 0)]
    XCTAssertEqual(WeftScreenshotTarget.frontWindow(in: windows, at: point, pid: 42), target)
    XCTAssertNil(WeftScreenshotTarget.frontWindow(in: windows, at: .zero, pid: 42))
    windows.insert(window(43, layer: 0), at: 1)
    XCTAssertNil(WeftScreenshotTarget.frontWindow(in: windows, at: point, pid: 42))
  }

  func testRejectedPrepareAndDisconnectOnOppositeSidesOfHandoff() async {
    let client = TestPagePicker()
    client.rejectPrepare = true
    let fallback = await WeftScreenshotPicker.pick(target, using: client) {
      XCTFail("Must not dismiss the desktop")
      return false
    }
    guard case .keepDesktop = fallback else { return XCTFail() }
    XCTAssertEqual(client.steps, ["prepare 77 42", "close"])
    let disconnected = TestPagePicker()
    let result = await WeftScreenshotPicker.pick(target, using: disconnected) {
      disconnected.steps.append("hide")
      return true
    }
    guard case .cancelled = result else { return XCTFail() }
    XCTAssertEqual(disconnected.steps, ["prepare 77 42", "hide", "begin", "close"])
  }

  func testCancelledSessionCannotBeginAndLateImageCannotReopenIt() async throws {
    let client = TestPagePicker()
    let result = await WeftScreenshotPicker.pick(target, using: client) { false }
    guard case .cancelled = result else { return XCTFail() }
    XCTAssertEqual(client.steps, ["prepare 77 42", "close"])

    let session = ScreenshotSession(revision: 4)
    let frame = try XCTUnwrap(
      CGContext(
        data: nil, width: 50, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    session.show(frame)
    let page = try XCTUnwrap(frame.cropping(to: CGRect(x: 0, y: 0, width: 10, height: 20)))
    let ready = TestPagePicker()
    ready.reply = page
    let picked = await WeftScreenshotPicker.pick(target, using: ready) {
      session.releaseDesktop()
      XCTAssertNil(session.image)
      XCTAssertNil(session.beginExport())
      return true
    }
    guard case .preview(let image) = picked else { return XCTFail() }
    XCTAssertTrue(session.previewWebSelection(image))
    XCTAssertEqual(session.phase, .preview)
    XCTAssertTrue(session.image === page)
    XCTAssertFalse(session.previewWebSelection(frame))
    XCTAssertTrue(session.beginExport() === page)
    session.close()
    XCTAssertFalse(session.previewWebSelection(page))
    XCTAssertNil(session.image)
  }
}
