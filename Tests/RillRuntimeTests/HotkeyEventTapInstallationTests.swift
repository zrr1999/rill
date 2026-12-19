import ApplicationServices
import XCTest
@testable import RillPlatform

final class HotkeyEventTapInstallationTests: XCTestCase {
  func testPrivatePortCanBeReusedAndReinstalledAfterTeardown() {
    let created = DispatchSemaphore(value: 0)
    let tap = HotkeyEventTap(
      physicalKeyStateProvider: { _ in false },
      healthChecker: .init(isValid: { CFMachPortIsValid($0) }, isEnabled: { _ in true }, enable: { _ in XCTFail() }),
      makeTap: { _, _ in
        // A private Mach port exercises the real run loop without observing a keyboard.
        var context = CFMachPortContext()
        let port = CFMachPortCreate(nil, { _, _, _, _ in }, &context, nil)
        created.signal()
        return port
      })
    defer { tap.uninstall() }
    XCTAssertTrue(tap.install())
    XCTAssertEqual(created.wait(timeout: .now()), .success)
    XCTAssertTrue(tap.install())
    XCTAssertEqual(created.wait(timeout: .now()), .timedOut)
    tap.uninstall()
    XCTAssertTrue(tap.install())
    XCTAssertEqual(created.wait(timeout: .now()), .success)
  }

  func testDelayedTapInstallationRetiresWithoutSpawningParallelWorkers() {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let cancelled = DispatchSemaphore(value: 0)
    let tap = HotkeyEventTap(
      physicalKeyStateProvider: { _ in false },
      installTimeout: .milliseconds(20),
      makeTap: { _, _ in
        started.signal()
        _ = release.wait(timeout: .now() + 2)
        if Thread.current.isCancelled { cancelled.signal() }
        return nil
      })
    XCTAssertFalse(tap.install())
    XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
    XCTAssertFalse(tap.install())
    XCTAssertEqual(started.wait(timeout: .now()), .timedOut)
    release.signal()
    XCTAssertEqual(cancelled.wait(timeout: .now() + 1), .success)
  }

  func testUninstallPreventsPublicationEvenAfterTheSystemCreatedAPort() {
    let checking = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let tap = HotkeyEventTap(
      physicalKeyStateProvider: { _ in false },
      healthChecker: .init(
        isValid: { CFMachPortIsValid($0) },
        isEnabled: { _ in
          if !Thread.current.isCancelled {
            checking.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 2), .success)
          }
          return true
        },
        enable: { _ in XCTFail() }),
      makeTap: { _, _ in
        var context = CFMachPortContext()
        return CFMachPortCreate(nil, { _, _, _, _ in }, &context, nil)
      })
    DispatchQueue.global().async {
      XCTAssertFalse(tap.install())
      finished.signal()
    }
    XCTAssertEqual(checking.wait(timeout: .now() + 1), .success)
    tap.uninstall()
    resume.signal()
    XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
  }
}
