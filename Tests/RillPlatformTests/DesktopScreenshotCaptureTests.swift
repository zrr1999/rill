import AppKit
import XCTest
@testable import RillPlatform

@MainActor
final class DesktopScreenshotCaptureTests: XCTestCase {
  private typealias Source = DesktopScreenshotCapture.Source
  private let source = Source(frame: CGRect(x: -1920, y: 300, width: 1920, height: 1080), scale: 2, foregroundPID: 21, sensitivePIDs: [41])

  func testCaptureUsesDisplayPixelsWithoutCursorAudioOrVoiceReferenceDownsampling() throws {
    let configuration = try DesktopScreenshotCapture.configuration(size: source.frame.size, scale: source.scale)
    XCTAssertEqual(configuration.width, 3840)
    XCTAssertEqual(configuration.height, 2160)
    XCTAssertFalse(configuration.showsCursor)
    XCTAssertFalse(configuration.capturesAudio)
    let original = try DesktopScreenshotCapture.configuration(size: source.frame.size, scale: 1)
    XCTAssertEqual(original.width, 1920)
    XCTAssertEqual(original.height, 1080)
    XCTAssertThrowsError(try DesktopScreenshotCapture.configuration(size: .zero, scale: 2))
    XCTAssertThrowsError(try DesktopScreenshotCapture.configuration(size: source.frame.size, scale: .infinity))
  }

  func testExclusionsNormalizeBothRuleAndRuntimeIdentifiers() {
    let exclusions = ScreenCaptureExclusions([" example.Vault "])
    XCTAssertTrue(exclusions.isSensitive("Example.VAULT"))
    XCTAssertFalse(exclusions.isSensitive("example.vault-copy"))
  }

  func testRevocationOrSourceChangeDuringDiscoveryPreventsCapture() async throws {
    var current: Source? = source
    let changed = Source(frame: source.frame, scale: 1, foregroundPID: source.foregroundPID, sensitivePIDs: source.sensitivePIDs)
    for replacement in [nil, changed] {
      current = source
      do {
        _ = try await DesktopScreenshotCapture.capture(
          source: { current },
          prepare: {
            current = replacement
            return {
              XCTFail("The old display filter must not run")
              throw DesktopScreenshotCapture.Failure.unavailable
            }
          })
        XCTFail("A stale request must fail")
      } catch DesktopScreenshotCapture.Failure.unavailable {}
    }
  }

  private func sampleFrame() throws -> CGImage {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try XCTUnwrap(context.makeImage())
  }

  func testCancellingDuringRenderingDiscardsTheCompletedFrame() async throws {
    let image = try sampleFrame()
    let task = Task { @MainActor [source] in
      try await DesktopScreenshotCapture.capture(
        source: { source },
        prepare: {
          {
            withUnsafeCurrentTask { $0?.cancel() }
            return image
          }
        })
    }
    do {
      _ = try await task.value
      XCTFail("A cancelled frame must not be shown")
    } catch is CancellationError {}
  }

  func testFrameSurvivesOnlyAnUnchangedCapture() async throws {
    let image = try sampleFrame()
    let newSensitiveApp = Source(frame: source.frame, scale: source.scale, foregroundPID: source.foregroundPID, sensitivePIDs: [41, 42])
    let switchedApp = Source(frame: source.frame, scale: source.scale, foregroundPID: 22, sensitivePIDs: source.sensitivePIDs)
    for replacement in [nil, newSensitiveApp, switchedApp, source] {
      var current: Source? = source
      do {
        let frame = try await DesktopScreenshotCapture.capture(
          source: { current },
          prepare: {
            {
              current = replacement
              return image
            }
          })
        XCTAssertEqual(replacement, source)
        XCTAssertTrue(frame === image)
      } catch DesktopScreenshotCapture.Failure.unavailable {
        XCTAssertNotEqual(replacement, source)
      }
    }
  }
}
