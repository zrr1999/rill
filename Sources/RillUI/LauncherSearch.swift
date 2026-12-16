import Foundation
import RillCore

/// Searchable names are prepared off the main actor once per directory refresh.
/// The record store keeps its own matching policy, filters and cache.
struct LauncherEntry: Identifiable, Sendable {
  let application: LauncherApplication
  private let names: [String]
  private let initials: String
  private let approximation: SearchApproximation

  var id: URL { application.id }
  var title: String { application.name }
  var primaryCommand: LauncherCommand { .openApplication(application) }
  var commands: [LauncherCommand] { [primaryCommand, .reveal(application.url)] }

  init(application: LauncherApplication) throws {
    self.application = application
    let stem = application.url.deletingPathExtension().lastPathComponent
    var aliases = Set([application.name, stem])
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
    return nil
  }

  @concurrent
  static func prepare(_ apps: [LauncherApplication]) async throws -> [Self] {
    try apps.map(Self.init)
  }

  @concurrent
  static func search(_ entries: [Self], query: String, recent: [URL]) async throws -> [Self] {
    let text = SearchText.fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
    let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
    var ranked: [(entry: Self, score: Int, recency: Int)] = []
    for entry in entries {
      try Task.checkCancellation()
      var score = 0
      if !text.isEmpty && !entry.names.contains(text) {
        let scores = terms.compactMap(entry.score)
        guard scores.count == terms.count else { continue }
        score = scores.reduce(1, +)
      }
      let recency = recent.firstIndex(of: entry.id) ?? (recent.count + (entry.application.isRunning ? 0 : 1))
      ranked.append((entry, score, recency))
    }
    // Swift's stable sort preserves catalog order for equal matches.
    return ranked.sorted { ($0.score, $0.recency) < ($1.score, $1.recency) }.map(\.entry)
  }
}
