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
      let matches = try await LauncherEntry.search(entries, query: term, recent: [.application(apps[0])])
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
        if $0 == .open(.application(apps[2])) { throw CocoaError(.fileNoSuchFile) }
        performed.append($0)
      }, setShortcut: { _ in false })
    launcher.start()
    await launcher.waitForSearch()
    launcher.move(1)
    let open = try XCTUnwrap(launcher.command())
    XCTAssertEqual(open, .open(.application(apps[1])))
    launcher.toggleActions()
    launcher.move(1)
    let reveal = try XCTUnwrap(launcher.command())
    XCTAssertEqual(reveal, .reveal(.application(apps[1])))
    XCTAssertEqual(launcher.command(at: 0), open)
    XCTAssertTrue(launcher.dismissLayer())
    XCTAssertFalse(launcher.dismissLayer())
    XCTAssertNil(launcher.command(at: 9))
    try await launcher.execute(open)
    try await launcher.execute(.reveal(.application(apps[0])))
    do {
      try await launcher.execute(.open(.application(apps[2])))
      XCTFail("Missing app should fail")
    } catch let error as CocoaError {
      XCTAssertEqual(error.code, .fileNoSuchFile)
    }
    XCTAssertEqual(performed, [open, .reveal(.application(apps[0]))])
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
        }, recentProjects: { _ in [] }, perform: { _ in }, setShortcut: { _ in true })
      launcher.start()
      await launcher.waitForSearch()
      launcher.start()
      launcher.setQuery("terminal")
      while pending == nil || launcher.isSearching { await Task.yield() }
      XCTAssertEqual(launcher.command(), .open(.application(prefix)))
      if chooseRow { launcher.toggleActions() }
      pending?.resume(returning: [prefix, exact])
      await launcher.waitForSearch()
      XCTAssertEqual(launcher.command(), .open(.application(chooseRow ? prefix : exact)))
      XCTAssertEqual(launcher.actionIndex, chooseRow ? 0 : nil)
      launcher.shutdown()
    }
  }

  func testCancelledOpenCannotReorderTheNextVisit() async {
    let apps = [app("First"), app("Second")]
    var pending: CheckedContinuation<Void, Never>?
    let launcher = LauncherModel(
      applications: { apps }, recentProjects: { _ in [] },
      perform: { _ in await withCheckedContinuation { pending = $0 } },
      setShortcut: { _ in true })
    let open = Task { try await launcher.execute(.open(.application(apps[1]))) }
    while pending == nil { await Task.yield() }
    open.cancel()
    pending?.resume()
    _ = await open.result
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .open(.application(apps[0])))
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
    XCTAssertEqual(launcher.command(), .open(.application(current)))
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
    XCTAssertEqual(launcher.command(), .open(.project(primary, using: .cursor, sources: [.cursor, .vsCode])))
    XCTAssertEqual(launcher.command(at: 1), .open(.project(checkout, using: .vsCode, sources: [.vsCode])))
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
    XCTAssertEqual(choice, .open(.project(primary, using: .vsCode, sources: [.cursor, .vsCode])))
    XCTAssertEqual(launcher.command(at: 2), .reveal(.project(primary, using: .cursor, sources: [.cursor, .vsCode])))
    launcher.stop()
    try await launcher.execute(choice)
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), choice)
    launcher.configureProjects(.vsCode, enabled: false)
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .open(.project(primary, using: .cursor, sources: [.cursor])))
    do {
      try await launcher.execute(choice)
      XCTFail("A disabled editor should not receive a pending project")
    } catch is CancellationError {}
    launcher.shutdown()
  }

  func testCodexSharesLocalFoldersButNeverOffersRemoteOrWorkspaceActions() async throws {
    let folder = try XCTUnwrap(RecentProject(uri: "file:///work/Atlas"))
    let remote = try XCTUnwrap(RecentProject(uri: "vscode-remote://ssh-remote+build/work/Atlas"))
    let workspace = try XCTUnwrap(RecentProject(uri: "file:///work/team.code-workspace", isWorkspace: true))
    let launcher = LauncherModel(
      applications: { [] }, recentProjects: { $0 == .codex ? [folder] : [folder, remote, workspace] },
      perform: { _ in }, setShortcut: { _ in true })
    let store = UITestSettingsStore(storage: [.launcherVSCodeProjectsEnabled: "true"])
    let model = makeHarness(settingsStore: store, launcher: launcher).model
    await model.waitForInitialVoiceConfiguration()
    XCTAssertEqual(launcher.projectEditors, [.vsCode])
    model.setLauncherProjects(.codex, enabled: true)
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(folder), .project(remote), .project(workspace)])
    launcher.toggleActions()
    let codex = try XCTUnwrap(launcher.command(at: 1))
    XCTAssertEqual(codex, .open(.project(folder, using: .codex, sources: [.vsCode, .codex])))
    launcher.toggleActions()
    launcher.move(1)
    launcher.toggleActions()
    XCTAssertEqual(launcher.actions?.commands, [.open(.project(remote, using: .vsCode, sources: [.vsCode]))])
    launcher.toggleActions()
    launcher.move(1)
    launcher.toggleActions()
    let target = LauncherTarget.project(workspace, using: .vsCode, sources: [.vsCode])
    XCTAssertEqual(launcher.actions?.commands, [.open(target), .reveal(target)])
    launcher.stop()
    try await launcher.execute(codex)
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), codex)
    await model.flushPendingPersistenceWrites()
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.launcherCodexProjectsEnabled], "true")
    model.setLauncherProjects(.vsCode, enabled: false)
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(folder)])
    XCTAssertEqual(launcher.command(), .open(.project(folder, using: .codex, sources: [.codex])))
    launcher.shutdown()
    await model.recordWorkspace.shutdown()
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
    XCTAssertEqual(launcher.command(), .open(.application(application)))
    model.setLauncherProjects(.vsCode, enabled: true)
    launcher.toggleProjects()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .open(.project(sample, using: .vsCode, sources: [.vsCode])))
    launcher.toggleActions()
    XCTAssertEqual(launcher.actions?.commands.count, 2)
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

  func testOneSlowHistoryDoesNotBlockAnotherOrChangeAnOpenAction() async throws {
    let project = try XCTUnwrap(RecentProject(uri: "file:///work/Atlas"))
    let gate = ProjectReadGate()
    let launcher = LauncherModel(
      applications: { [] },
      recentProjects: { editor in editor == .cursor ? await gate.wait() : [project] },
      perform: { _ in }, setShortcut: { _ in true })
    launcher.configureProjects(.cursor, enabled: true)
    launcher.configureProjects(.vsCode, enabled: true)
    launcher.start()
    await gate.waitForReader()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while launcher.command() == nil, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(launcher.command(), .open(.project(project, using: .vsCode, sources: [.vsCode])))
    launcher.toggleActions()
    launcher.move(1)
    let reveal = LauncherCommand.reveal(.project(project, using: .vsCode, sources: [.vsCode]))
    XCTAssertEqual(launcher.command(), reveal)
    await gate.resolve([project])
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.count, 1)
    XCTAssertEqual(launcher.command(), reveal)
    XCTAssertTrue(launcher.dismissLayer())
    XCTAssertEqual(launcher.command(), .open(.project(project, using: .cursor, sources: [.cursor, .vsCode])))
    launcher.shutdown()
  }

  func testOptOutKeepsOtherSourcesRecentChoiceAndRevokesCrossEditorActions() async throws {
    let privateProject = try XCTUnwrap(RecentProject(uri: "file:///work/CursorOnly"))
    let first = try XCTUnwrap(RecentProject(uri: "file:///work/First"))
    let recent = try XCTUnwrap(RecentProject(uri: "file:///work/Recent"))
    var opened: [LauncherCommand] = []
    let launcher = LauncherModel(
      applications: { [] },
      recentProjects: { $0 == .cursor ? [privateProject] : [first, recent] },
      perform: { opened.append($0) }, setShortcut: { _ in true })
    launcher.configureProjects(.cursor, enabled: true)
    launcher.configureProjects(.vsCode, enabled: true)
    launcher.start()
    await launcher.waitForSearch()
    let choice = try XCTUnwrap(launcher.command(at: 2))
    launcher.stop()
    try await launcher.execute(choice)
    launcher.start()
    launcher.setQuery("CursorOnly")
    await launcher.waitForSearch()
    launcher.toggleActions()
    let crossEditor = try XCTUnwrap(launcher.command(at: 1))
    let reveal = try XCTUnwrap(launcher.command(at: 2))
    launcher.stop()
    launcher.configureProjects(.cursor, enabled: false)
    for stale in [crossEditor, reveal] {
      do {
        try await launcher.execute(stale)
        XCTFail("The project came only from a disabled source")
      } catch is CancellationError {}
    }
    XCTAssertEqual(opened, [choice])
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .open(.project(recent, using: .vsCode, sources: [.vsCode])))
    launcher.shutdown()
  }

  func testOptOutDuringAnOpenDoesNotRestoreTheRevokedPreference() async throws {
    let first = try XCTUnwrap(RecentProject(uri: "file:///work/First"))
    let other = try XCTUnwrap(RecentProject(uri: "file:///work/Other"))
    let gate = ProjectReadGate()
    let launcher = LauncherModel(
      applications: { [] }, recentProjects: { $0 == .cursor ? [first, other] : [] },
      perform: { _ in _ = await gate.wait() }, setShortcut: { _ in true })
    launcher.configureProjects(.cursor, enabled: true)
    launcher.configureProjects(.vsCode, enabled: true)
    launcher.start()
    await launcher.waitForSearch()
    launcher.move(1)
    launcher.toggleActions()
    let choice = try XCTUnwrap(launcher.command(at: 1))
    launcher.stop()
    let pending = Task { try await launcher.execute(choice) }
    await gate.waitForReader()
    launcher.configureProjects(.cursor, enabled: false)
    await gate.resolve([])
    try await pending.value
    launcher.configureProjects(.cursor, enabled: true)
    launcher.start()
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.results.map(\.id), [.project(first), .project(other)])
    XCTAssertEqual(launcher.command(at: 1), .open(.project(other, using: .cursor, sources: [.cursor])))
    launcher.shutdown()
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
    XCTAssertEqual(launcher.command(), .open(.application(apps[1])))
    await gate.resolve([project])
    await launcher.waitForSearch()
    XCTAssertEqual(launcher.command(), .open(.application(apps[1])))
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
