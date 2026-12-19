import Foundation
import Observation
import RillCore

@MainActor @Observable
public final class LauncherModel {
  private let applications: @MainActor () async throws -> [LauncherApplication]
  private let recentProjects: @Sendable (ProjectEditor) async throws -> [RecentProject]
  private let perform: @MainActor (LauncherCommand) async throws -> Void
  private let setShortcut: ((@MainActor () -> Void)?) -> Bool
  private var catalog: [LauncherEntry] = []
  private var recent: [LauncherTarget] = []
  private var reads: [ProjectEditor: Task<Void, Never>] = [:]
  private var histories: [ProjectEditor: [RecentProject]] = [:]
  private var projects: [LauncherEntry] = []
  private var projectRefresh: Task<Void, Never>?
  private(set) var projectEditors: Set<ProjectEditor> = []
  private(set) var projectsOnly = false

  var isLoadingProjects: Bool { !reads.isEmpty || projectRefresh != nil }
  var unavailableEditors: Set<ProjectEditor> {
    guard state == .open else { return [] }
    return projectEditors.subtracting(histories.keys).subtracting(reads.keys)
  }

  private var refresh: Task<Void, Never>?
  private var search: Task<Void, Never>?
  private enum State { case closed, open, shutdown }
  private var state = State.closed
  // An untouched selection follows the best match as fresh results arrive.
  private var chosenIndex: Int?

  package var showPanel: (() -> Void)?
  private(set) var shortcutEnabled = false
  private(set) var shortcutUnavailable = false
  var isRefreshing: Bool { refresh != nil }
  var isSearching: Bool { search != nil }
  private(set) var openFailed = false
  private(set) var results: [LauncherEntry] = []
  var selection: Int { chosenIndex ?? 0 }
  // Keep the visible action list stable while a second history arrives.
  private(set) var actions: (commands: [LauncherCommand], index: Int)?
  var actionIndex: Int? { actions?.index }
  private(set) var query = ""

  func setQuery(_ text: String) {
    guard state == .open, text != query else { return }
    query = text
    openFailed = false
    filter(resetSelection: true)
  }

  package init(
    applications: @escaping @MainActor () async throws -> [LauncherApplication],
    recentProjects: @escaping @Sendable (ProjectEditor) async throws -> [RecentProject],
    perform: @escaping @MainActor (LauncherCommand) async throws -> Void,
    setShortcut: @escaping ((@MainActor () -> Void)?) -> Bool
  ) {
    self.applications = applications
    self.recentProjects = recentProjects
    self.perform = perform
    self.setShortcut = setShortcut
  }

  func configureShortcut(enabled: Bool) {
    guard state != .shutdown else { return }
    shortcutEnabled = enabled
    let callback: @MainActor () -> Void = { [weak self] in self?.showPanel?() }
    shortcutUnavailable = !setShortcut(enabled ? callback : nil) && enabled
  }

  func configureProjects(_ editor: ProjectEditor, enabled: Bool) {
    guard state != .shutdown, projectEditors.contains(editor) != enabled else { return }
    if enabled {
      projectEditors.insert(editor)
      if state == .open { readHistory(editor) }
    } else {
      projectEditors.remove(editor)
      recent.removeAll { !$0.permitted(by: projectEditors) }
      guard state == .open else { return }
      reads.removeValue(forKey: editor)?.cancel()
      histories[editor] = nil
      // Remove revoked targets immediately, before re-ranking the remaining sources.
      results.removeAll { !$0.target.permitted(by: projectEditors) }
      projects.removeAll { !$0.target.permitted(by: projectEditors) }
      filter(resetSelection: true)
      updateProjects()
    }
  }

  package func toggleProjects() {
    guard state == .open else { return }
    projectsOnly.toggle()
    openFailed = false
    filter(resetSelection: true)
  }

  private func readHistory(_ editor: ProjectEditor) {
    reads[editor] = Task { [weak self, recentProjects] in
      let history = try? await recentProjects(editor)
      guard let self, !Task.isCancelled else { return }
      self.reads[editor] = nil
      self.histories[editor] = history
      if history != nil { self.updateProjects() }
    }
  }

  private func updateProjects() {
    projectRefresh?.cancel()
    projectRefresh = nil
    guard !histories.isEmpty else { return }
    projectRefresh = Task { [weak self, histories, recent] in
      guard let entries = try? await LauncherEntry.projects(histories, recent: recent),
        let self, !Task.isCancelled
      else { return }
      self.projectRefresh = nil
      self.projects = entries
      self.filter()
    }
  }

  package func start() {
    guard state != .shutdown else { return }
    stop()
    openFailed = false
    state = .open
    for editor in projectEditors { readHistory(editor) }
    if !catalog.isEmpty { filter() }
    refresh = Task { [weak self, applications] in
      let updated = try? await LauncherEntry.prepare(applications())
      guard let self, !Task.isCancelled else { return }
      self.refresh = nil
      guard let updated else { return }
      self.catalog = updated
      if !self.projectsOnly { self.filter() }
    }
  }

  private func filter(resetSelection: Bool = false) {
    search?.cancel()
    if resetSelection {
      chosenIndex = nil
      actions = nil
    }
    let chosen = chosenIndex == nil ? nil : selected?.id
    let apps = projectsOnly ? [] : catalog
    search = Task { [weak self, projects, query, recent] in
      guard let rows = try? await LauncherEntry.search(apps, projects: projects, query: query, recent: recent),
        !Task.isCancelled, let self
      else { return }
      self.results = rows
      self.chosenIndex = chosen.flatMap { id in rows.firstIndex { $0.id == id } }
      if self.chosenIndex == nil { self.actions = nil }
      self.search = nil
    }
  }

  func waitForSearch() async {
    await refresh?.value
    for read in reads.values { await read.value }
    await projectRefresh?.value
    await search?.value
  }

  package func stop() {
    guard state == .open else { return }
    state = .closed
    query = ""
    for read in reads.values { read.cancel() }
    reads = [:]
    histories = [:]
    projectRefresh?.cancel()
    projectRefresh = nil
    projects = []
    projectsOnly = false
    refresh?.cancel()
    search?.cancel()
    refresh = nil
    search = nil
    chosenIndex = nil
    actions = nil
    results = []
  }

  package func shutdown() {
    stop()
    state = .shutdown
    showPanel = nil
    recent = []
    catalog = []
    _ = setShortcut(nil)
  }

  var selected: LauncherEntry? { results.indices.contains(selection) ? results[selection] : nil }

  func move(_ amount: Int) {
    guard !isSearching, selected != nil else { return }
    if let actions {
      self.actions?.index = min(max(0, actions.index + amount), actions.commands.count - 1)
    } else {
      chosenIndex = min(max(0, selection + amount), results.count - 1)
    }
  }

  package func toggleActions() {
    guard !isSearching, let selected else { return }
    chosenIndex = selection
    let editors = ProjectEditor.allCases.filter { histories[$0] != nil }
    actions = actions == nil ? (selected.commands(editors: editors), 0) : nil
  }

  package func dismissLayer() -> Bool {
    if actions != nil {
      actions = nil
    } else if projectsOnly {
      toggleProjects()
    } else {
      return false
    }
    return true
  }

  package func command(at index: Int? = nil) -> LauncherCommand? {
    guard !isSearching else { return nil }
    if let actions {
      let target = index ?? actions.index
      return actions.commands.indices.contains(target) ? actions.commands[target] : nil
    }
    let target = index ?? selection
    return results.indices.contains(target) ? results[target].primaryCommand : nil
  }

  package func execute(_ command: LauncherCommand) async throws {
    let target = command.target
    guard state != .shutdown, target.permitted(by: projectEditors) else { throw CancellationError() }
    try Task.checkCancellation()
    try await perform(command)
    try Task.checkCancellation()
    guard state != .shutdown, case .open = command, target.permitted(by: projectEditors) else { return }
    recent.removeAll { $0.id == target.id }
    recent.insert(target, at: 0)
    recent = Array(recent.prefix(32))
  }

  package func reportFailure() {
    openFailed = true
  }
}
