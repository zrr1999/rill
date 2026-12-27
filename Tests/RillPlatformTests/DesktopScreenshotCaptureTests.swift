import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import RillPlatform

@MainActor
final class DesktopScreenshotCaptureTests: XCTestCase {
  private typealias Source = DisplayCapture.Source
  private let source = Source(
    displayID: 1, frame: CGRect(x: -1920, y: 300, width: 1920, height: 1080), scale: 2, foregroundPID: 21, sensitivePIDs: [41, 42])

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

  func testExclusionsNormalizeBothRuleAndRuntimeIdentifiers() throws {
    let capture = DisplayCapture([" example.Vault "])
    let ownPID = ProcessInfo.processInfo.processIdentifier
    XCTAssertTrue(try capture.excludes(pid: ownPID, bundle: "example.rill", source: source))
    XCTAssertTrue(try capture.excludes(pid: ownPID + 1, bundle: "Example.VAULT", source: source))
    XCTAssertFalse(try capture.excludes(pid: ownPID + 1, bundle: "example.vault-copy", source: source))
  }

  func testOnlyIdentifiedNonSensitiveForegroundCanUseTheDiscoveredProcesses() throws {
    let capture = DisplayCapture([" example.Vault "])
    let running: [DisplayCapture.Application] = [
      (21, "example.editor"), (41, "Example.VAULT"), (42, "example.vault"), (51, nil), (61, "example.vault-copy"),
    ]
    XCTAssertEqual(capture.sensitivePIDs(foreground: (21, "example.editor"), running: running), source.sensitivePIDs)
    for bundle in [nil, "  ", "EXAMPLE.VAULT"] {
      XCTAssertNil(capture.sensitivePIDs(foreground: (21, bundle), running: running))
    }
    XCTAssertNil(capture.sensitivePIDs(foreground: (41, "example.editor"), running: running))
    XCTAssertThrowsError(try capture.excludes(pid: source.foregroundPID, bundle: "Example.Vault", source: source))
    // ScreenCaptureKit can report a different identifier for a process already protected by Workspace.
    XCTAssertTrue(try capture.excludes(pid: 41, bundle: "", source: source))
    XCTAssertTrue(try capture.excludes(pid: 42, bundle: "example.helper", source: source))
    XCTAssertFalse(try capture.excludes(pid: 51, bundle: "example.helper", source: source))
  }

  func testMissingDisplayAndCancellationRejectTheRequestBeforeDiscovery() async throws {
    let capture = DesktopScreenshotCapture()
    do {
      _ = try await capture.capture(displayID: kCGNullDirectDisplay, excludingApplications: [])
      XCTFail("A disconnected display must not fall back to the main screen")
    } catch DisplayCapture.Failure.unavailable {}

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
    let changed = Source(
      displayID: 1, frame: source.frame, scale: 1, foregroundPID: source.foregroundPID, sensitivePIDs: source.sensitivePIDs)
    let moved = Source(
      displayID: 2, frame: source.frame, scale: source.scale, foregroundPID: source.foregroundPID, sensitivePIDs: source.sensitivePIDs)
    let protectedAppLaunched = Source(
      displayID: 1, frame: source.frame, scale: source.scale, foregroundPID: source.foregroundPID, sensitivePIDs: [41, 42, 43])
    for replacement in [nil, changed, moved, protectedAppLaunched] {
      current = source
      do {
        _ = try await DisplayCapture.capture(
          source: { current },
          prepare: { initial in
            XCTAssertEqual(initial, self.source)
            current = replacement
            return {
              XCTFail("The old display filter must not run")
              throw DisplayCapture.Failure.unavailable
            }
          })
        XCTFail("A stale request must fail")
      } catch DisplayCapture.Failure.unavailable {}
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

  func testCancellationDuringSourceValidationOrRenderingDiscardsTheFrame() async throws {
    let image = try sampleFrame()
    for cancelAt in 1...4 {
      let task = Task { @MainActor [source] in
        var step = 0
        func advance() {
          step += 1
          if step == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
          XCTAssertLessThanOrEqual(step, cancelAt, "Do not continue after cancellation")
        }
        return try await DisplayCapture.capture(
          source: {
            advance()
            return source
          },
          prepare: { _ in
            XCTAssertFalse(Task.isCancelled)
            return {
              advance()
              return image
            }
          })
      }
      do {
        _ = try await task.value
        XCTFail("A cancelled frame must not be shown (step \(cancelAt))")
      } catch is CancellationError {}
    }
  }

  func testFrameSurvivesOnlyAnUnchangedCapture() async throws {
    let image = try sampleFrame()
    let newSensitiveApp = Source(
      displayID: 1, frame: source.frame, scale: source.scale, foregroundPID: source.foregroundPID, sensitivePIDs: [41, 42, 43])
    let switchedApp = Source(
      displayID: 1, frame: source.frame, scale: source.scale, foregroundPID: 22, sensitivePIDs: source.sensitivePIDs)
    for replacement in [nil, newSensitiveApp, switchedApp, source] {
      var current: Source? = source
      do {
        let frame = try await DisplayCapture.capture(
          source: { current },
          prepare: { _ in
            {
              current = replacement
              return image
            }
          })
        XCTAssertEqual(replacement, source)
        XCTAssertTrue(frame === image)
      } catch DisplayCapture.Failure.unavailable {
        XCTAssertNotEqual(replacement, source)
      }
    }
  }
}
