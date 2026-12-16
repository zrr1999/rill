import AppKit
import RillCore
import XCTest

@testable import RillUI

@MainActor
final class LauncherTests: XCTestCase {
  private func app(_ name: String, stem: String? = nil, running: Bool = false) -> LauncherApplication {
    LauncherApplication(
      url: URL(filePath: "/Applications/\(stem ?? name).app"), bundleIdentifier: "test.\(name)",
      name: name, isRunning: running)
  }

  func testSearchPrefersExactThenPrefixAndSupportsAliasesAndPinyin() async throws {
    let apps = [
      app("X Terminal", running: true), app("Terminal Pro"), app("Term"), app("剪贴板", stem: "Clipboard"),
      app("Visual Studio Code"), app("Café"),
    ]
    let entries = try await LauncherEntry.prepare(apps)
    for (term, expected) in [
      ("TERM", ["Term", "Terminal Pro", "X Terminal"]), ("jtb", ["剪贴板"]), ("jiantieban", ["剪贴板"]),
      ("clipboard", ["剪贴板"]), ("vsc", ["Visual Studio Code"]), ("vscode", ["Visual Studio Code"]), ("cafe", ["Café"]), ("studio missing", []),
      ("termiinal pro", ["Terminal Pro"]), ("   ", apps.map(\.name)),
    ] {
      let matches = try await LauncherEntry.search(entries, query: term, recent: [apps[0].url])
      XCTAssertEqual(matches.map(\.title), expected, term)
    }
  }

  func testKeyboardActionsAndOnlySuccessfulLaunchesAffectNextVisit() async throws {
    let apps = [app("Notes"), app("Cursor"), app("Terminal")]
    var performed: [LauncherCommand] = []
    let launcher = LauncherModel(
      applications: { apps },
      perform: {
        if $0 == .openApplication(apps[2]) { throw CocoaError(.fileNoSuchFile) }
        performed.append($0)
      }, setShortcut: { _ in false })
    launcher.start()
    await launcher.waitForSearch()
    launcher.move(1)
    let open = try XCTUnwrap(launcher.command())
    XCTAssertEqual(open, .openApplication(apps[1]))
    launcher.toggleActions()
    launcher.move(1)
    let reveal = try XCTUnwrap(launcher.command())
    XCTAssertEqual(reveal, .reveal(apps[1].url))
    XCTAssertEqual(launcher.command(at: 0), open)
    XCTAssertTrue(launcher.dismissActions())
    XCTAssertFalse(launcher.dismissActions())
    XCTAssertNil(launcher.command(at: 9))
    try await launcher.execute(open)
    try await launcher.execute(.reveal(apps[0].url))
    do {
      try await launcher.execute(.openApplication(apps[2]))
      XCTFail("Missing app should fail")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileNoSuchFile)
    }
    XCTAssertEqual(performed, [open, .reveal(apps[0].url)])
    launcher.setQuery("no")
    XCTAssertNil(launcher.command(), "Never dispatch a previous query's selection")
    launcher.setQuery("cursor")
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.title), ["Cursor"])
    launcher.stop()
    XCTAssertEqual(launcher.query, "")
    XCTAssertNil(launcher.command())
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), open)
    launcher.shutdown()
  }

  func testRefreshFollowsTheBestMatchUntilTheUserChoosesARow() async {
    let prefix = app("Terminal Pro")
    let exact = app("Terminal")
    for chooseRow in [false, true] {
      var pending: CheckedContinuation<[LauncherApplication], Never>?
      var visits = 0
      let launcher = LauncherModel(
        applications: {
          visits += 1
          if visits == 1 { return [prefix] }
          return await withCheckedContinuation { pending = $0 }
        }, perform: { _ in }, setShortcut: { _ in true })
      launcher.start()
      await launcher.waitForSearch()
      launcher.start()
      launcher.setQuery("terminal")
      while pending == nil || launcher.isSearching { await Task.yield() }
      XCTAssertEqual(launcher.command(), .openApplication(prefix))
      if chooseRow { launcher.toggleActions() }
      pending?.resume(returning: [prefix, exact])
      await launcher.waitForSearch()
      XCTAssertEqual(launcher.command(), .openApplication(chooseRow ? prefix : exact))
      XCTAssertEqual(launcher.actionIndex, chooseRow ? 0 : nil)
      launcher.shutdown()
    }
  }

  func testCancelledOpenCannotReorderTheNextVisit() async {
    let apps = [app("First"), app("Second")]
    var pending: CheckedContinuation<Void, Never>?
    let launcher = LauncherModel(
      applications: { apps },
      perform: { _ in await withCheckedContinuation { pending = $0 } },
      setShortcut: { _ in true })
    let open = Task { try await launcher.execute(.openApplication(apps[1])) }
    while pending == nil { await Task.yield() }
    open.cancel()
    pending?.resume()
    _ = await open.result
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .openApplication(apps[0]))
    launcher.shutdown()
  }

  func testLateDirectoryRefreshCannotReplaceANewerVisit() async {
    var pending: CheckedContinuation<[LauncherApplication], Never>?
    var visits = 0
    let current = app("Current")
    let launcher = LauncherModel(
      applications: {
        visits += 1
        if visits == 1 { return await withCheckedContinuation { pending = $0 } }
        return [current]
      }, perform: { _ in }, setShortcut: { _ in false })
    launcher.start()
    while pending == nil { await Task.yield() }
    launcher.start()
    await launcher.waitForSearch()
    pending?.resume(returning: [app("Stale")])
    await waitForMainRunLoopDefaultMode()
    XCTAssertEqual(launcher.command(), .openApplication(current))
    launcher.shutdown()
  }

  func testShortcutRestorationConflictRetryAndShutdown() async {
    let store = UITestSettingsStore(storage: [.launcherShortcutEnabled: "true"])
    var registered: (@MainActor () -> Void)?
    var conflict = true
    var requests = 0
    let launcher = LauncherModel(
      applications: { [] }, perform: { _ in },
      setShortcut: { action in
        registered = conflict ? nil : action
        return !conflict
      })
    launcher.showPanel = { requests += 1 }
    let model = makeHarness(settingsStore: store, launcher: launcher).model
    await model.waitForInitialVoiceConfiguration()
    XCTAssertTrue(launcher.shortcutEnabled)
    XCTAssertTrue(launcher.shortcutUnavailable)
    XCTAssertNil(registered)
    conflict = false
    launcher.configureShortcut(enabled: true)
    XCTAssertFalse(launcher.shortcutUnavailable)
    registered?()
    XCTAssertEqual(requests, 1)
    model.setLauncherShortcutEnabled(false)
    XCTAssertNil(registered)
    await model.flushPendingPersistenceWrites()
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.launcherShortcutEnabled], "false")
    model.setLauncherShortcutEnabled(true)
    XCTAssertNotNil(registered)
    model.beginApplicationShutdown()
    XCTAssertNil(registered)
    XCTAssertNil(launcher.showPanel)
    await model.recordWorkspace.shutdown()
  }
}
