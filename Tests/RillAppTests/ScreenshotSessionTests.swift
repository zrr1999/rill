import CoreGraphics
import ImageIO
import XCTest

@testable import RillApp
import RillPlatform
@testable import RillUI

@MainActor
final class ScreenshotSessionTests: XCTestCase {
  private func frame() throws -> CGImage {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 40, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 16, width: 40, height: 16))
    return try XCTUnwrap(context.makeImage())
  }

  func testCropUsesTopLeftAndRealPixelScaleAndDoesNotExportUntilConfirmed() async throws {
    let image = try frame()
    let session = ScreenshotSession(revision: 1)
    session.show(image)
    XCTAssertNil(session.beginExport())
    XCTAssertFalse(session.select(.zero))
    XCTAssertFalse(session.select(CGRect(x: -1, y: 0, width: 8, height: 8)))
    let crop = ScreenshotView.pixels(
      CGRect(x: -2, y: 0, width: 8.25, height: 7.5), within: CGSize(width: 20, height: 16), image: image)
    XCTAssertEqual(crop, CGRect(x: 0, y: 0, width: 13, height: 15))
    XCTAssertTrue(session.select(crop))
    XCTAssertEqual(session.phase, .preview)
    XCTAssertFalse(session.select(nil))
    let selection = try XCTUnwrap(session.beginExport())
    XCTAssertNil(session.beginExport())
    let data = try await DesktopScreenshotCapture.png(selection)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(result.width, 13)
    XCTAssertEqual(result.height, 15)
    let sample = try XCTUnwrap(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    sample.draw(result, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    XCTAssertEqual(sample.data?.load(as: UInt8.self), 255)
    session.retry()
    XCTAssertEqual(session.phase, .retry)
    XCTAssertTrue(session.canExport)
    session.close()
    XCTAssertNil(session.beginExport())
  }

  func testEntireDisplayAndLateCompletionAfterCancellation() async throws {
    let image = try frame()
    let session = ScreenshotSession(revision: 0)
    session.show(image)
    XCTAssertTrue(session.select(nil))
    XCTAssertTrue(session.beginExport() === image)
    session.close()
    session.retry()
    session.show(image)
    XCTAssertNil(session.image)
    XCTAssertFalse(session.canExport)
  }
}
