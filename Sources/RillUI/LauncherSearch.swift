import Foundation
import RillCore

extension LauncherCommand {
  var entryID: LauncherEntry.ID? {
    switch self {
    case .openApplication(let app): .application(app.url)
    case .openProject(let project, _): .project(project)
    case .reveal: nil
    }
  }
}

/// Searchable names are prepared off the main actor once per directory refresh.
/// The record store keeps its own matching policy, filters and cache.
struct LauncherEntry: Identifiable, Sendable {
  enum ID: Hashable, Sendable {
    case application(URL)
    case project(RecentProject)
  }

  let id: ID
  let title: String
  let commands: [LauncherCommand]
  private let names: [String]
  private let initials: String
  private let approximation: SearchApproximation
  private let context: String

  var isRunning: Bool {
    if case .openApplication(let app) = commands.first { return app.isRunning }
    return false
  }

  private init(
    id: ID, title: String, stem: String, context: String = "", commands: [LauncherCommand]
  ) throws {
    self.id = id
    self.title = title
    self.commands = commands
    self.context = SearchText.fold(context)
    var aliases = Set([title, stem])
    let parts = stem.split { !$0.isLetter && !$0.isNumber }
    if parts.count > 2, let last = parts.last {
      // Visual Studio Code → vscode
      aliases.insert(String(parts.dropLast().compactMap(\.first)) + last)
    }
    names = aliases.map(SearchText.fold)
    initials = SearchText.fold(String(parts.compactMap(\.first)))
    approximation = try SearchApproximation(names.joined(separator: " "))
  }

  private func score(_ term: String) -> Int? {
    if names.contains(term) { return 0 }
    if names.contains(where: { $0.hasPrefix(term) }) { return 1 }
    if initials.hasPrefix(term) || (2...40).contains(term.count) && approximation.pinyin.contains(where: { $0.matches(term) }) { return 2 }
    if names.contains(where: { $0.contains(term) }) { return 3 }
    if (2...40).contains(term.utf8.count), term.utf8.allSatisfy({ (97...122).contains($0) }),
      approximation.words.contains(where: { SearchText.isNear(term, $0) })
    {
      return 4
    }
    return context.contains(term) ? 5 : nil
  }

  @concurrent
  static func prepare(_ apps: [LauncherApplication]) async throws -> [Self] {
    try apps.map { app in
      try Self(
        id: .application(app.url), title: app.name, stem: app.url.deletingPathExtension().lastPathComponent,
        commands: [.openApplication(app), .reveal(app.url)])
    }
  }

  /// Histories contain an ordering, not comparable timestamps. Interleave by
  /// position, preferring Cursor on ties, regardless of which read finished first.
  @concurrent
  static func projects(_ sources: [ProjectEditor: [RecentProject]], recent: [LauncherCommand]) async throws -> [Self] {
    let editors = ProjectEditor.allCases.filter { sources[$0] != nil }
    var origin: [RecentProject: ProjectEditor] = [:]
    var ordered: [RecentProject] = []
    for rank in 0..<(sources.values.map(\.count).max() ?? 0) {
      for editor in editors {
        guard let history = sources[editor], history.indices.contains(rank) else { continue }
        let project = history[rank]
        if origin[project] == nil {
          ordered.append(project)
          origin[project] = editor
        } else if editor == .cursor {
          origin[project] = editor
        }
      }
    }
    return try ordered.map { project in
      try Task.checkCancellation()
      let id = ID.project(project)
      let preferred = recent.first { $0.entryID == id } ?? origin[project].map { .openProject(project, using: $0) }
      var choices = editors.map { LauncherCommand.openProject(project, using: $0) }
      if let preferred, let index = choices.firstIndex(of: preferred), index != 0 {
        choices.insert(choices.remove(at: index), at: 0)
      }
      if let local = project.localURL { choices.append(.reveal(local)) }
      return try Self(
        id: id, title: project.name, stem: project.name,
        context: (project.remoteName ?? "") + project.path, commands: choices)
    }
  }

  @concurrent
  static func search(_ entries: [Self], query: String, recent: [LauncherCommand]) async throws -> [Self] {
    let text = SearchText.fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
    let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
    var ranked: [(entry: Self, score: Int, recency: Int)] = []
    var projects = 0
    for entry in entries {
      try Task.checkCancellation()
      var score = 0
      if !text.isEmpty && !entry.names.contains(text) {
        let scores = terms.compactMap(entry.score)
        guard scores.count == terms.count else { continue }
        score = scores.reduce(1, +)
      }
      let priority: Int
      switch entry.id {
      case .application: priority = entry.isRunning ? 0 : 2
      case .project:
        priority = !text.isEmpty || projects < 5 ? 1 : 3
        projects += 1
      }
      let recency = recent.firstIndex { $0.entryID == entry.id } ?? (recent.count + priority)
      ranked.append((entry, score, recency))
    }
    // Swift's stable sort preserves catalog order for equal matches.
    return ranked.sorted { ($0.score, $0.recency) < ($1.score, $1.recency) }.map(\.entry)
  }
}
