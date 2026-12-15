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
  private var recent: [LauncherCommand] = []
  private var projects: [LauncherEntry] = []
  private var projectRefresh: Task<Void, Never>?
  private(set) var projectEditors: Set<ProjectEditor> = []
  private(set) var unavailableEditors: Set<ProjectEditor> = []
  private(set) var projectsOnly = false
  private(set) var isLoadingProjects = false
  private var refresh: Task<Void, Never>?
  private var search: Task<Void, Never>?
  private var stopped = false
  private var active = false
  private var selectionWasMoved = false

  package var showPanel: (() -> Void)?
  private(set) var shortcutEnabled = false
  private(set) var shortcutUnavailable = false
  private(set) var isRefreshing = false
  private(set) var isSearching = false
  private(set) var openFailed = false
  private(set) var results: [LauncherEntry] = []
  private(set) var selection = 0
  private(set) var actionIndex: Int?
  private(set) var query = ""

  func setQuery(_ text: String) {
    guard active, text != query else { return }
    query = text
    openFailed = false
    actionIndex = nil
    filter(keepingSelection: false)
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
    guard !stopped else { return }
    shortcutEnabled = enabled
    let callback: @MainActor () -> Void = { [weak self] in self?.showPanel?() }
    shortcutUnavailable = !setShortcut(enabled ? callback : nil) && enabled
  }

  func configureProjects(_ editor: ProjectEditor, enabled: Bool) {
    guard !stopped, projectEditors.contains(editor) != enabled else { return }
    if enabled {
      projectEditors.insert(editor)
    } else {
      projectEditors.remove(editor)
      recent.removeAll {
        // A project from this source may have been opened in another editor.
        if case .openProject = $0 { return true }
        return false
      }
    }
    guard active else { return }
    projectRefresh?.cancel()
    projectRefresh = nil
    projects = []
    unavailableEditors = []
    actionIndex = nil
    results = []
    filter(keepingSelection: false)
    refreshProjects()
  }

  package func toggleProjects() {
    guard active else { return }
    projectsOnly.toggle()
    actionIndex = nil
    openFailed = false
    filter(keepingSelection: false)
  }

  private func refreshProjects() {
    isLoadingProjects = !projectEditors.isEmpty
    guard isLoadingProjects else { return }
    projectRefresh = Task { [weak self, projectEditors, recentProjects, recent] in
      let sources = await withTaskGroup(of: (ProjectEditor, [RecentProject]?).self) { group in
        for editor in projectEditors {
          group.addTask { (editor, try? await recentProjects(editor)) }
        }
        var histories: [ProjectEditor: [RecentProject]] = [:]
        for await (editor, history) in group { histories[editor] = history }
        return histories
      }
      guard !Task.isCancelled, let entries = try? await LauncherEntry.projects(sources, recent: recent),
        let self, !Task.isCancelled
      else { return }
      self.unavailableEditors = projectEditors.subtracting(sources.keys)
      self.projects = entries
      self.isLoadingProjects = false
      self.filter(keepingSelection: true)
    }
  }

  package func start() {
    guard !stopped else { return }
    stop()
    openFailed = false
    active = true
    isRefreshing = true
    refreshProjects()
    if !catalog.isEmpty { filter(keepingSelection: false) }
    refresh = Task { [weak self, applications] in
      let updated = try? await LauncherEntry.prepare(applications())
      guard let self, !Task.isCancelled else { return }
      self.isRefreshing = false
      guard let updated else { return }
      self.catalog = updated
      self.filter(keepingSelection: true)
    }
  }

  private func filter(keepingSelection: Bool) {
    search?.cancel()
    if !keepingSelection { selectionWasMoved = false }
    let previous = selectionWasMoved ? selected?.id : nil
    isSearching = true
    let entries = projectsOnly ? projects : catalog + projects
    search = Task { [weak self, query, recent] in
      guard let rows = try? await LauncherEntry.search(entries, query: query, recent: recent),
        !Task.isCancelled, let self
      else { return }
      self.results = rows
      self.selection = rows.firstIndex { $0.id == previous } ?? 0
      if self.selected?.id != previous {
        self.selectionWasMoved = false
        self.actionIndex = nil
      }
      self.isSearching = false
    }
  }

  func waitForSearch() async {
    await refresh?.value
    await projectRefresh?.value
    await search?.value
  }

  package func stop() {
    active = false
    query = ""
    refresh?.cancel()
    projectRefresh?.cancel()
    projectRefresh = nil
    projectsOnly = false
    projects = []
    isLoadingProjects = false
    unavailableEditors = []
    search?.cancel()
    refresh = nil
    search = nil
    isRefreshing = false
    isSearching = false
    selection = 0
    selectionWasMoved = false
    actionIndex = nil
    results = []
  }

  package func shutdown() {
    stopped = true
    stop()
    showPanel = nil
    recent = []
    catalog = []
    _ = setShortcut(nil)
  }

  var selected: LauncherEntry? { results.indices.contains(selection) ? results[selection] : nil }

  func move(_ amount: Int) {
    guard !isSearching, let selected else { return }
    if let actionIndex {
      self.actionIndex = min(max(0, actionIndex + amount), selected.commands.count - 1)
    } else {
      selection = min(max(0, selection + amount), results.count - 1)
      selectionWasMoved = true
    }
  }

  package func toggleActions() {
    guard !isSearching, selected != nil else { return }
    selectionWasMoved = true
    actionIndex = actionIndex == nil ? 0 : nil
  }

  package func dismissLayer() -> Bool {
    if actionIndex != nil {
      actionIndex = nil
    } else if projectsOnly {
      toggleProjects()
    } else {
      return false
    }
    return true
  }

  package func command(at index: Int? = nil) -> LauncherCommand? {
    guard !isSearching else { return nil }
    if let actionIndex, let selected {
      let target = index ?? actionIndex
      return selected.commands.indices.contains(target) ? selected.commands[target] : nil
    }
    let target = index ?? selection
    return results.indices.contains(target) ? results[target].commands.first : nil
  }

  package func execute(_ command: LauncherCommand) async throws {
    guard !stopped else { throw CancellationError() }
    try Task.checkCancellation()
    func permitted() -> Bool {
      if case .openProject(_, let editor) = command { return projectEditors.contains(editor) }
      return true
    }
    guard permitted() else { throw CancellationError() }
    try await perform(command)
    if !stopped, permitted(), let id = command.entryID {
      recent.removeAll { $0.entryID == id }
      recent.insert(command, at: 0)
      recent = Array(recent.prefix(32))
    }
  }

  package func reportFailure() {
    openFailed = true
  }
}
