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
  private(set) var actionIndex: Int?
  private(set) var query = ""

  func setQuery(_ text: String) {
    guard state == .open, text != query else { return }
    query = text
    openFailed = false
    filter(resetSelection: true)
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
    guard state != .shutdown else { return }
    shortcutEnabled = enabled
    let callback: @MainActor () -> Void = { [weak self] in self?.showPanel?() }
    shortcutUnavailable = !setShortcut(enabled ? callback : nil) && enabled
  }

  package func start() {
    guard state != .shutdown else { return }
    stop()
    openFailed = false
    state = .open
    if !catalog.isEmpty { filter() }
    refresh = Task { [weak self, applications] in
      let updated = try? await LauncherEntry.prepare(applications())
      guard let self, !Task.isCancelled else { return }
      self.refresh = nil
      guard let updated else { return }
      self.catalog = updated
      self.filter()
    }
  }

  private func filter(resetSelection: Bool = false) {
    search?.cancel()
    if resetSelection {
      chosenIndex = nil
      actionIndex = nil
    }
    let chosen = chosenIndex == nil ? nil : selected?.id
    search = Task { [weak self, catalog, query, recent] in
      guard let rows = try? await LauncherEntry.search(catalog, query: query, recent: recent),
        !Task.isCancelled, let self
      else { return }
      self.results = rows
      self.chosenIndex = chosen.flatMap { id in rows.firstIndex { $0.id == id } }
      if self.chosenIndex == nil { self.actionIndex = nil }
      self.search = nil
    }
  }

  func waitForSearch() async {
    await refresh?.value
    await search?.value
  }

  package func stop() {
    guard state == .open else { return }
    state = .closed
    query = ""
    refresh?.cancel()
    search?.cancel()
    refresh = nil
    search = nil
    chosenIndex = nil
    actionIndex = nil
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
    guard !isSearching, let selected else { return }
    if let actionIndex {
      self.actionIndex = min(max(0, actionIndex + amount), selected.commands.count - 1)
    } else {
      chosenIndex = min(max(0, selection + amount), results.count - 1)
    }
  }

  package func toggleActions() {
    guard !isSearching, selected != nil else { return }
    chosenIndex = selection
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
    return results.indices.contains(target) ? results[target].primaryCommand : nil
  }

  package func execute(_ command: LauncherCommand) async throws {
    guard state != .shutdown else { throw CancellationError() }
    try Task.checkCancellation()
    try await perform(command)
    try Task.checkCancellation()
    guard state != .shutdown else { return }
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
