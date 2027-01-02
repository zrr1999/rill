import Foundation
import RillCore

extension LauncherTarget {
  var title: String {
    switch self {
    case .application(let app): app.name
    case .project(let project, _, _): project.name
    }
  }

  func permitted(by editors: Set<ProjectEditor>) -> Bool {
    switch self {
    case .application: true
    case .project(_, let editor, let sources):
      editors.contains(editor) && !sources.isDisjoint(with: editors)
    }
  }
}

/// Searchable names are prepared off the main actor once per directory refresh.
/// The record store keeps its own matching policy, filters and cache.
struct LauncherEntry: Identifiable, Sendable {
  let target: LauncherTarget
  let detail: String
  private let names: [String]
  private let initials: String
  private let approximation: SearchApproximation
  private let context: String

  var id: LauncherTarget.ID { target.id }
  var title: String { target.title }
  var primaryCommand: LauncherCommand { .open(target) }

  func commands(editors: [ProjectEditor]) -> [LauncherCommand] {
    var actions = [primaryCommand]
    if case .project(let project, let preferred, let sources) = target {
      for editor in editors where editor != preferred && editor.provider.destination(for: project) != nil {
        actions.append(.open(.project(project, using: editor, sources: sources)))
      }
    }
    if target.localURL != nil { actions.append(.reveal(target)) }
    return actions
  }

  private init(target: LauncherTarget, stem: String, context: String = "") throws {
    self.target = target
    switch target {
    case .application(let app):
      detail = (app.url.path as NSString).abbreviatingWithTildeInPath
    case .project(let project, _, _):
      if let name = project.remoteName {
        detail = name + " · " + project.path
      } else {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        detail =
          project.path.hasPrefix(home + "/")
          ? "~" + project.path.dropFirst(home.count)
          : project.path
      }
    }
    self.context = SearchText.fold(context)
    var aliases = Set([target.title, stem])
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
      try Self(target: .application(app), stem: app.url.deletingPathExtension().lastPathComponent)
    }
  }

  // Only ranks are comparable. Interleave by rank, breaking ties in registration order.
  @concurrent
  static func projects(
    _ histories: [ProjectEditor: [RecentProject]], recent: [LauncherTarget]
  ) async throws -> [Self] {
    let editors = ProjectEditor.allCases.filter { histories[$0] != nil }
    var preferred: [RecentProject: ProjectEditor] = [:]
    for case .project(let project, let editor, _) in recent where editors.contains(editor) {
      preferred[project] = editor
    }
    var sources: [RecentProject: Set<ProjectEditor>] = [:]
    var ordered: [RecentProject] = []
    for rank in 0..<(histories.values.map(\.count).max() ?? 0) {
      try Task.checkCancellation()
      for editor in editors {
        guard let history = histories[editor], history.indices.contains(rank) else { continue }
        let project = history[rank]
        if sources[project] == nil { ordered.append(project) }
        sources[project, default: []].insert(editor)
      }
    }
    return try ordered.compactMap { project in
      guard let origins = sources[project], let editor = preferred[project] ?? editors.first(where: origins.contains)
      else { return nil }
      return try Self(
        target: .project(project, using: editor, sources: origins), stem: project.name,
        context: (project.remoteName ?? "") + project.path)
    }
  }

  @concurrent
  static func search(
    _ apps: [Self], projects: [Self] = [], query: String, recent: [LauncherTarget]
  ) async throws -> [Self] {
    let ranks = Dictionary(uniqueKeysWithValues: recent.enumerated().map { ($0.element.id, $0.offset) })
    let text = SearchText.fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
    let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
    var ranked: [(entry: Self, score: Int, recency: Int)] = []
    var projectCount = 0
    for entry in [apps, projects].joined() {
      try Task.checkCancellation()
      var score = 0
      if !text.isEmpty && !entry.names.contains(text) {
        let scores = terms.compactMap(entry.score)
        guard scores.count == terms.count else { continue }
        score = scores.reduce(1, +)
      }
      let priority: Int
      switch entry.target {
      case .application(let app): priority = app.isRunning ? 0 : 2
      case .project:
        priority = !text.isEmpty || projectCount < 5 ? 1 : 3
        projectCount += 1
      }
      let recency = ranks[entry.id] ?? (recent.count + priority)
      ranked.append((entry, score, recency))
    }
    // Swift's stable sort preserves catalog order for equal matches.
    return ranked.sorted { ($0.score, $0.recency) < ($1.score, $1.recency) }.map(\.entry)
  }
}
