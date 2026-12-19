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
    let commands = apps.map { LauncherCommand.open(.application($0)) }
    XCTAssertEqual(commands.map { $0.target.id }, [.application(first), .application(second), .application(extra)])
    XCTAssertEqual(apps.map(\.isRunning), [true, false, true])
    XCTAssertTrue(apps.allSatisfy { $0.name == "Application" })
  }

  func testMissingTargetCannotOpenOrRevealAnotherInstallation() async {
    let url = URL(filePath: "/nonexistent/RillTest.app")
    let app = LauncherApplication(url: url, bundleIdentifier: "test.rill.launcher", name: "Test", isRunning: false)
    for command in [LauncherCommand.open(.application(app)), .reveal(.application(app))] {
      do {
        try await ApplicationLauncher.perform(command)
        XCTFail("A missing URL must not fall back to a different target")
      } catch {
        XCTAssertEqual((error as? CocoaError)?.code, .fileNoSuchFile)
      }
    }
  }

  func testShortcutDispatchIgnoresRepeatsAndReleasesEveryReservation() throws {
    // Exercise the real Carbon handler on this process only. Never claim a system shortcut.
    var key = EventHotKeyID()
    var destination: EventTargetRef?
    var reservationResults = [true, false, true].makeIterator()
    var releases = 0
    let shortcut = LauncherShortcut { identifier, target in
      guard reservationResults.next() == true else { return nil }
      key = identifier
      destination = target
      return { releases += 1 }
    }
    var presses = 0
    XCTAssertTrue(shortcut.update { presses += 1 })
    let target = try XCTUnwrap(destination)
    func send(_ kind: Int, key: EventHotKeyID) throws -> OSStatus {
      var event: EventRef?
      let status = CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0, 0, &event)
      XCTAssertEqual(status, noErr)
      let message = try XCTUnwrap(event)
      defer { ReleaseEvent(message) }
      var key = key
      XCTAssertEqual(
        SetEventParameter(
          message, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
          MemoryLayout<EventHotKeyID>.size, &key), noErr)
      return SendEventToEventTarget(message, target)
    }
    let other = EventHotKeyID(signature: key.signature, id: key.id + 1)
    XCTAssertEqual(try send(kEventHotKeyPressed, key: other), OSStatus(eventNotHandledErr))
    XCTAssertEqual(try send(kEventHotKeyPressed, key: key), noErr)
    XCTAssertEqual(try send(kEventHotKeyPressed, key: key), noErr)
    XCTAssertEqual(presses, 1)
    XCTAssertEqual(try send(kEventHotKeyReleased, key: key), noErr)
    XCTAssertEqual(try send(kEventHotKeyPressed, key: key), noErr)
    XCTAssertEqual(presses, 2)

    XCTAssertFalse(shortcut.update { XCTFail("A failed reservation must leave no handler") })
    XCTAssertEqual(releases, 1)
    XCTAssertEqual(try send(kEventHotKeyPressed, key: key), OSStatus(eventNotHandledErr))
    XCTAssertTrue(shortcut.update { presses += 1 })
    XCTAssertEqual(try send(kEventHotKeyPressed, key: key), noErr)
    XCTAssertEqual(presses, 3)
    XCTAssertTrue(shortcut.update(nil))
    XCTAssertTrue(shortcut.update(nil))
    XCTAssertEqual(releases, 2)
    XCTAssertEqual(try send(kEventHotKeyReleased, key: key), OSStatus(eventNotHandledErr))
  }

  func testRemoteTargetsUseTheSelectedEditorsSchemeAndEncodeOnlyPathData() async throws {
    let project = try XCTUnwrap(RecentProject(uri: "vscode-remote://ssh-remote%2Bbuild/project%20A/%23sample%3F"))
    let remote = LauncherTarget.project(project, using: .cursor, sources: [.cursor])
    XCTAssertNil(remote.localURL)
    do {
      try await ApplicationLauncher.perform(.reveal(remote))
      XCTFail("A remote path must never be interpreted as a local Finder target")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileNoSuchFile)
    }
    for (editor, scheme) in [(ProjectEditor.cursor, "cursor"), (.vsCode, "vscode")] {
      let target = try await ApplicationLauncher.projectURL(project, editor: editor)
      XCTAssertEqual(target.scheme, scheme)
      XCTAssertEqual(target.host(), "vscode-remote")
      XCTAssertEqual(target.path(percentEncoded: false), "/ssh-remote+build/project A/#sample?")
      XCTAssertNil(target.query())
      XCTAssertNil(target.fragment)
    }
  }

  func testCodexOpensOnlyLocalFoldersAsOneEscapedNewThreadPath() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: "\(UUID().uuidString) 中文+#?&x=%20", directoryHint: .isDirectory)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    let folder = try XCTUnwrap(RecentProject(uri: root.absoluteString))
    let url = try await ApplicationLauncher.projectURL(folder, editor: .codex)
    XCTAssertEqual(url.scheme, "codex")
    XCTAssertEqual(url.host(), "threads")
    XCTAssertEqual(url.path, "/new")
    XCTAssertNil(url.fragment)
    let query = try XCTUnwrap(url.query(percentEncoded: true))
    XCTAssertFalse(query.contains("+"))
    XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "path", value: root.path)])

    let file = root.appending(path: "team.code-workspace")
    try Data("{}".utf8).write(to: file)
    let workspace = try XCTUnwrap(RecentProject(uri: file.absoluteString, isWorkspace: true))
    let remote = try XCTUnwrap(RecentProject(uri: "vscode-remote://ssh-remote+build/work"))
    for project in [workspace, remote] {
      do {
        _ = try await ApplicationLauncher.projectURL(project, editor: .codex)
        XCTFail("Codex must not reinterpret a workspace or remote as a local folder")
      } catch let error as CocoaError {
        XCTAssertEqual(error.code, .fileReadUnsupportedScheme)
      }
    }
  }

  func testLocalProjectIsCheckedOnlyAtOpenAndRetainsItsKind() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? manager.removeItem(at: root) }
    let folder = try XCTUnwrap(RecentProject(uri: root.absoluteString))
    do {
      _ = try await ApplicationLauncher.projectURL(folder, editor: .cursor)
      XCTFail("Missing folders should fail before contacting the editor")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileNoSuchFile)
    }
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    let source = LauncherTarget.project(folder, using: .cursor, sources: [.cursor])
    let alternate = LauncherTarget.project(folder, using: .vsCode, sources: [.cursor, .vsCode])
    XCTAssertEqual(source.id, alternate.id)
    XCTAssertEqual(alternate.localURL, folder.localURL)
    let openedFolder = try await ApplicationLauncher.projectURL(folder, editor: .cursor)
    XCTAssertEqual(openedFolder.path, root.path)
    let file = root.appending(path: "team α.code-workspace")
    try Data("{}".utf8).write(to: file)
    let workspace = try XCTUnwrap(RecentProject(uri: file.absoluteString, isWorkspace: true))
    let openedWorkspace = try await ApplicationLauncher.projectURL(workspace, editor: .vsCode)
    XCTAssertEqual(openedWorkspace, file)
    do {
      _ = try await ApplicationLauncher.projectURL(try XCTUnwrap(RecentProject(uri: file.absoluteString)), editor: .cursor)
      XCTFail("A file must not masquerade as a folder")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileNoSuchFile)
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
