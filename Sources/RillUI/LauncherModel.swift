import Foundation
import Observation
import RillCore

@MainActor @Observable
public final class LauncherModel {
  private let applications: @MainActor () async throws -> [LauncherApplication]
  private let perform: @MainActor (LauncherCommand) async throws -> Void
  private let setShortcut: ((@MainActor () -> Void)?) -> Bool
  private var catalog: [LauncherEntry] = []
  private var recent: [URL] = []
  private var refresh: Task<Void, Never>?
  private var search: Task<Void, Never>?
  private var stopped = false
  private var active = false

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
    perform: @escaping @MainActor (LauncherCommand) async throws -> Void,
    setShortcut: @escaping ((@MainActor () -> Void)?) -> Bool
  ) {
    self.applications = applications
    self.perform = perform
    self.setShortcut = setShortcut
  }

  func configureShortcut(enabled: Bool) {
    guard !stopped else { return }
    shortcutEnabled = enabled
    let callback: @MainActor () -> Void = { [weak self] in self?.showPanel?() }
    shortcutUnavailable = !setShortcut(enabled ? callback : nil) && enabled
  }

  package func start() {
    guard !stopped else { return }
    stop()
    openFailed = false
    active = true
    isRefreshing = true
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
    isSearching = true
    search = Task { [weak self, catalog, query, recent] in
      guard let rows = try? await LauncherEntry.search(catalog, query: query, recent: recent),
        !Task.isCancelled, let self
      else { return }
      let previous = keepingSelection ? self.selected?.id : nil
      self.results = rows
      self.selection = rows.firstIndex { $0.id == previous } ?? 0
      if self.selected?.id != previous { self.actionIndex = nil }
      self.isSearching = false
    }
  }

  func waitForSearch() async {
    await refresh?.value
    await search?.value
  }

  package func stop() {
    active = false
    query = ""
    refresh?.cancel()
    search?.cancel()
    refresh = nil
    search = nil
    isRefreshing = false
    isSearching = false
    selection = 0
    actionIndex = nil
    results = []
  }

  package func shutdown() {
    stopped = true
    stop()
    showPanel = nil
    _ = setShortcut(nil)
  }

  var selected: LauncherEntry? { results.indices.contains(selection) ? results[selection] : nil }

  func move(_ amount: Int) {
    guard !isSearching, let selected else { return }
    if let actionIndex {
      self.actionIndex = min(max(0, actionIndex + amount), selected.commands.count - 1)
    } else {
      selection = min(max(0, selection + amount), results.count - 1)
    }
  }

  package func toggleActions() {
    guard !isSearching, selected != nil else { return }
    actionIndex = actionIndex == nil ? 0 : nil
  }

  package func dismissActions() -> Bool {
    guard actionIndex != nil else { return false }
    actionIndex = nil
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
    try await perform(command)
    if case .openApplication(let app) = command {
      recent.removeAll { $0 == app.id }
      recent.insert(app.id, at: 0)
      recent = Array(recent.prefix(32))
    }
  }

  package func reportFailure() {
    openFailed = true
  }
}
