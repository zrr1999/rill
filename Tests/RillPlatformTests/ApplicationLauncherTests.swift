import AppKit
import Carbon
import XCTest

@testable import RillCore
@testable import RillPlatform

@MainActor
final class ApplicationLauncherTests: XCTestCase {
  func testCatalogKeepsDistinctInstallationsAndSkipsHelpers() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? manager.removeItem(at: root) }
    func makeApp(_ path: String, background: Bool = false) throws -> URL {
      let url = root.appending(path: path, directoryHint: .isDirectory)
      let contents = url.appending(path: "Contents")
      try manager.createDirectory(at: contents, withIntermediateDirectories: true)
      let info: [String: Any] = [
        "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.rill.launcher",
        "CFBundleName": "Test", "CFBundleDisplayName": "Application", "LSBackgroundOnly": background,
      ]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: contents.appending(path: "Info.plist"))
      return url
    }
    let first = try makeApp("Apps/Test.app")
    let second = try makeApp("Apps/Utilities/Test.app")
    let extra = try makeApp("Other/Running.app")
    _ = try makeApp("Apps/Test.app/Contents/Helper.app")
    _ = try makeApp("Apps/Vendor/Resources/Data/Helper.app")
    _ = try makeApp("Apps/Worker.app", background: true)
    _ = try makeApp("Apps/.Hidden.app")
    let apps = try await ApplicationLauncher.catalog(roots: [root.appending(path: "Apps")], running: [extra, first])
    XCTAssertEqual(apps.map(\.url), [first, second, extra])
    XCTAssertEqual(apps.map(\.isRunning), [true, false, true])
    XCTAssertTrue(apps.allSatisfy { $0.name == "Application" })
  }

  func testMissingTargetCannotOpenOrRevealAnotherInstallation() async {
    let url = URL(filePath: "/nonexistent/RillTest.app")
    let app = LauncherApplication(url: url, bundleIdentifier: "test.rill.launcher", name: "Test", isRunning: false)
    for command in [LauncherCommand.openApplication(app), .reveal(url)] {
      do {
        try await ApplicationLauncher.perform(command)
        XCTFail("A missing URL must not fall back to a different target")
      } catch {
        XCTAssertEqual((error as? CocoaError)?.code, .fileNoSuchFile)
      }
    }
  }

  func testOnlyEnabledCommandSpaceConflicts() {
    func binding(_ modifiers: Int, enabled: Bool = true) -> [String: NSNumber] {
      [
        "kHISymbolicHotKeyEnabled": NSNumber(value: enabled),
        "kHISymbolicHotKeyCode": NSNumber(value: kVK_Space),
        "kHISymbolicHotKeyModifiers": NSNumber(value: modifiers),
      ]
    }
    XCTAssertTrue(LauncherShortcut.hasConflict([binding(cmdKey)]))
    XCTAssertFalse(LauncherShortcut.hasConflict([binding(cmdKey, enabled: false), binding(cmdKey | optionKey)]))
  }
}
