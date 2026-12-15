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
      let matches = try await LauncherEntry.search(entries, query: term, recent: [.openApplication(apps[0])])
      XCTAssertEqual(matches.map(\.title), expected, term)
    }
  }

  func testKeyboardActionsAndOnlySuccessfulLaunchesAffectNextVisit() async throws {
    let apps = [app("Notes"), app("Cursor"), app("Terminal")]
    var performed: [LauncherCommand] = []
    let launcher = LauncherModel(
      applications: { apps },
      recentProjects: { _ in [] },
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
    XCTAssertTrue(launcher.dismissLayer())
    XCTAssertFalse(launcher.dismissLayer())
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

  func testLateDirectoryRefreshCannotReplaceANewerVisit() async {
    var pending: CheckedContinuation<[LauncherApplication], Never>?
    var visits = 0
    let current = app("Current")
    let launcher = LauncherModel(
      applications: {
        visits += 1
        if visits == 1 { return await withCheckedContinuation { pending = $0 } }
        return [current]
      }, recentProjects: { _ in [] }, perform: { _ in }, setShortcut: { _ in false })
    launcher.start()
    while pending == nil { await Task.yield() }
    launcher.start()
    await launcher.waitForSearch()
    pending?.resume(returning: [app("Stale")])
    await waitForMainRunLoopDefaultMode()
    XCTAssertEqual(launcher.command(), .openApplication(current))
    launcher.shutdown()
  }

  func testProjectsShareRankingKeepWorktreesSeparateAndRememberEditorOnlyOnSuccess() async throws {
    let primary = try XCTUnwrap(RecentProject(uri: "file:///work/Atlas"))
    let checkout = try XCTUnwrap(RecentProject(uri: "file:///worktrees/Atlas"))
    let remote = try XCTUnwrap(RecentProject(uri: "vscode-remote://ssh-remote%2Bbuild/home/Atlas"))
    let application = app("Atlas")
    let launcher = LauncherModel(
      applications: { [application] },
      recentProjects: { $0 == .cursor ? [primary, remote] : [checkout, primary] },
      perform: { _ in }, setShortcut: { _ in true })
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.application(application.url)])
    launcher.configureProjects(.cursor, enabled: true)
    launcher.configureProjects(.vsCode, enabled: true)
    launcher.toggleProjects()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(primary), .project(checkout), .project(remote)])
    XCTAssertEqual(launcher.command(), .openProject(primary, using: .cursor))
    XCTAssertEqual(launcher.command(at: 1), .openProject(checkout, using: .vsCode))
    launcher.setQuery("atlas build")
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(remote)])
    launcher.toggleActions()
    XCTAssertNil(launcher.command(at: 2), "Remote entries must never offer a Finder action")
    XCTAssertTrue(launcher.dismissLayer())
    XCTAssertTrue(launcher.projectsOnly)
    XCTAssertTrue(launcher.dismissLayer())
    XCTAssertFalse(launcher.projectsOnly)
    XCTAssertEqual(launcher.query, "atlas build")
    launcher.setQuery("work/atlas")
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(primary)])
    launcher.toggleActions()
    let choice = try XCTUnwrap(launcher.command(at: 1))
    XCTAssertEqual(choice, .openProject(primary, using: .vsCode))
    XCTAssertEqual(launcher.command(at: 2), .reveal(try XCTUnwrap(primary.localURL)))
    launcher.stop()
    try await launcher.execute(choice)
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), choice)
    launcher.configureProjects(.vsCode, enabled: false)
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .openProject(primary, using: .cursor))
    do {
      try await launcher.execute(choice)
      XCTFail("A disabled editor should not receive a pending project")
    } catch is CancellationError {}
    launcher.shutdown()
  }

  func testProjectReadFailureIsIndependentAndSettingsAreOptIn() async throws {
    let sample = try XCTUnwrap(RecentProject(uri: "file:///work/Local"))
    let application = app("Notes")
    let launcher = LauncherModel(
      applications: { [application] },
      recentProjects: { editor in
        if editor == .cursor { throw CocoaError(.fileReadCorruptFile) }
        return [sample]
      }, perform: { _ in }, setShortcut: { _ in true })
    let store = UITestSettingsStore(storage: [.launcherCursorProjectsEnabled: "true"])
    let model = makeHarness(settingsStore: store, launcher: launcher).model
    await model.waitForInitialVoiceConfiguration()
    XCTAssertEqual(launcher.projectEditors, [.cursor])
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.unavailableEditors, [.cursor])
    XCTAssertEqual(launcher.command(), .openApplication(application))
    model.setLauncherProjects(.vsCode, enabled: true)
    launcher.toggleProjects()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .openProject(sample, using: .vsCode))
    XCTAssertEqual(launcher.selected?.commands.count, 2)
    await model.flushPendingPersistenceWrites()
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.launcherVSCodeProjectsEnabled], "true")
    model.setLauncherProjects(.vsCode, enabled: false)
    XCTAssertTrue(launcher.results.isEmpty)
    await launcher.waitForSearch()
    XCTAssertNil(launcher.command())
    launcher.shutdown()
    await model.recordWorkspace.shutdown()
  }

  func testSlowProjectReadCannotStealSelectionOrPublishAfterOptOut() async throws {
    let apps = [app("First"), app("Second")]
    let project = try XCTUnwrap(RecentProject(uri: "file:///workspace/Project"))
    let gate = ProjectReadGate()
    let launcher = LauncherModel(
      applications: { apps }, recentProjects: { _ in await gate.wait() },
      perform: { _ in }, setShortcut: { _ in true })
    launcher.configureProjects(.cursor, enabled: true)
    launcher.start()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while launcher.results.count != 2, ContinuousClock.now < deadline { await Task.yield() }
    launcher.move(1)
    XCTAssertEqual(launcher.command(), .openApplication(apps[1]))
    await gate.resolve([project])
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .openApplication(apps[1]))
    XCTAssertEqual(launcher.results.count, 3)

    launcher.start()
    await gate.waitForReader()
    launcher.configureProjects(.cursor, enabled: false)
    await gate.resolve([project])
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), apps.map { .application($0.url) })
    XCTAssertTrue(launcher.unavailableEditors.isEmpty)
    launcher.shutdown()
  }

  func testShortcutRestorationConflictRetryAndShutdown() async {
    let store = UITestSettingsStore(storage: [.launcherShortcutEnabled: "true"])
    var registered: (@MainActor () -> Void)?
    var conflict = true
    var requests = 0
    let launcher = LauncherModel(
      applications: { [] }, recentProjects: { _ in [] }, perform: { _ in },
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

private actor ProjectReadGate {
  private var pending: CheckedContinuation<[RecentProject], Never>?

  func wait() async -> [RecentProject] {
    await withCheckedContinuation { pending = $0 }
  }

  func waitForReader() async {
    while pending == nil { await Task.yield() }
  }

  func resolve(_ projects: [RecentProject]) async {
    await waitForReader()
    pending?.resume(returning: projects)
    pending = nil
  }
}
