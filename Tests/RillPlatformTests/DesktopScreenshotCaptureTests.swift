import AppKit
import ImageIO
import UniformTypeIdentifiers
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
    let ownPID = ProcessInfo.processInfo.processIdentifier
    XCTAssertTrue(exclusions.excludes(pid: ownPID, bundle: "example.rill"))
    XCTAssertTrue(exclusions.excludes(pid: ownPID + 1, bundle: "Example.VAULT"))
    XCTAssertFalse(exclusions.excludes(pid: ownPID + 1, bundle: "example.vault-copy"))
  }

  func testOnlyIdentifiedNonSensitiveForegroundCanUseTheDiscoveredProcesses() {
    let exclusions = ScreenCaptureExclusions([" example.Vault "])
    let running: [ScreenCaptureExclusions.Application] = [
      (21, "example.editor"), (41, "Example.VAULT"), (42, "example.vault"), (51, nil), (61, "example.vault-copy"),
    ]
    XCTAssertEqual(exclusions.sensitivePIDs(foreground: (21, "example.editor"), running: running), [41, 42])
    for bundle in [nil, "  ", "EXAMPLE.VAULT"] {
      XCTAssertNil(exclusions.sensitivePIDs(foreground: (21, bundle), running: running))
    }
    XCTAssertNil(exclusions.sensitivePIDs(foreground: (41, "example.editor"), running: running))
    // ScreenCaptureKit can report a different identifier for a process already protected by Workspace.
    XCTAssertTrue(exclusions.excludes(pid: 41, bundle: "", protecting: [41, 42]))
    XCTAssertTrue(exclusions.excludes(pid: 42, bundle: "example.helper", protecting: [41, 42]))
    XCTAssertFalse(exclusions.excludes(pid: 51, bundle: "example.helper", protecting: [41, 42]))
  }

  func testMissingDisplayAndCancellationRejectTheRequestBeforeDiscovery() async throws {
    let capture = DesktopScreenshotCapture()
    do {
      _ = try await capture.capture(displayID: kCGNullDirectDisplay, excludingApplications: [])
      XCTFail("A disconnected display must not fall back to the main screen")
    } catch DesktopScreenshotCapture.Failure.unavailable {}

    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await capture.capture(displayID: kCGNullDirectDisplay, excludingApplications: [])
    }
    do {
      _ = try await cancelled.value
      XCTFail("A cancelled request must not capture")
    } catch is CancellationError {}
  }

  func testRevocationOrSourceChangeDuringDiscoveryPreventsCapture() async throws {
    var current: Source? = source
    let changed = Source(frame: source.frame, scale: 1, foregroundPID: source.foregroundPID, sensitivePIDs: source.sensitivePIDs)
    for replacement in [nil, changed] {
      current = source
      do {
        _ = try await DesktopScreenshotCapture.capture(
          source: { current },
          prepare: { protectedPIDs in
            XCTAssertEqual(protectedPIDs, self.source.sensitivePIDs)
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

  func testExportMatchesTheSavePanelTypeAndHonorsCancellation() async throws {
    let frame = try sampleFrame()
    let png = try await DesktopScreenshotCapture.png(frame)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
    XCTAssertEqual(DesktopScreenshotCapture.fileType, .png)
    XCTAssertEqual(CGImageSourceGetType(source) as String?, DesktopScreenshotCapture.fileType.identifier)

    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await DesktopScreenshotCapture.png(frame)
    }
    do {
      _ = try await cancelled.value
      XCTFail("A cancelled export must not return PNG data")
    } catch is CancellationError {}
  }

  func testCancellingDuringRenderingDiscardsTheCompletedFrame() async throws {
    let image = try sampleFrame()
    let task = Task { @MainActor [source] in
      try await DesktopScreenshotCapture.capture(
        source: { source },
        prepare: { _ in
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
          prepare: { _ in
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
