import Foundation
import GRDB
import RillCore

/// Editor-owned storage. Do not run Rill's migrations, key probes or file
/// permission maintenance here. A live read-only connection includes WAL data.
package enum EditorProjectHistory {
  @concurrent
  package static func read(_ editor: ProjectEditor) async throws -> [RecentProject] {
    let manager = FileManager.default
    let home = manager.homeDirectoryForCurrentUser
    switch editor.provider.history {
    case .code(let folder, let shared):
      guard let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      else { throw CocoaError(.fileNoSuchFile) }
      var locations = [support.appending(path: "\(folder)/User/globalStorage/state.vscdb")]
      if shared { locations.insert(home.appending(path: ".vscode-shared/sharedStorage/state.vscdb"), at: 0) }
      return try read(locations: locations)
    case .codex:
      return try readCodex(at: home.appending(path: ".codex/state_5.sqlite"))
    }
  }

  private static func connection(at url: URL) throws -> DatabaseQueue {
    try Task.checkCancellation()
    var configuration = Configuration()
    configuration.readonly = true
    configuration.prepareDatabase { try $0.execute(sql: "PRAGMA trusted_schema = OFF") }
    return try DatabaseQueue(path: url.path, configuration: configuration)
  }

  static func readCodex(at url: URL) throws -> [RecentProject] {
    try connection(at: url).read { database in
      // Use the sidebar's project and root order, never thread working directories.
      let paths = try Data.fetchCursor(
        database,
        sql: """
          SELECT CAST(r.path AS BLOB) FROM projects p JOIN project_roots r ON r.project_id = p.id
          WHERE typeof(r.path) = 'text' AND length(CAST(r.path AS BLOB)) <= 16384
          ORDER BY p.position, p.id, r.position LIMIT 512
          """)
      var seen = Set<RecentProject>()
      var projects: [RecentProject] = []
      while let data = try paths.next() {
        try Task.checkCancellation()
        guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/"), !path.hasPrefix("//"),
          let project = RecentProject(uri: URL(filePath: path, directoryHint: .isDirectory).absoluteString),
          seen.insert(project).inserted
        else { continue }
        projects.append(project)
      }
      return projects
    }
  }

  static func read(locations: [URL]) throws -> [RecentProject] {
    for url in locations where FileManager.default.fileExists(atPath: url.path) {
      let data = try connection(at: url).read { database in
        try Data.fetchOne(
          database,
          sql: """
            SELECT substr(CAST(value AS BLOB), 1, ?) FROM ItemTable
            WHERE key IN ('history.recentlyOpenedPathsList', 'recently.opened')
            ORDER BY key = 'history.recentlyOpenedPathsList' DESC LIMIT 1
            """, arguments: [maximumHistoryBytes + 1])
      }
      // An explicitly cleared shared history takes precedence over the legacy file.
      if let data { return try decode(data) }
    }
    return []
  }

  private static let maximumHistoryBytes = 4 * 1024 * 1024

  static func decode(_ data: Data) throws -> [RecentProject] {
    guard data.count <= maximumHistoryBytes, let history = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let entries = history["entries"] as? [Any]
    else { throw CocoaError(.fileReadCorruptFile) }
    var seen = Set<RecentProject>()
    var results: [RecentProject] = []
    for case let entry as [String: Any] in entries {
      try Task.checkCancellation()
      let folder = entry["folderUri"] as? String
      let workspace = entry["workspace"] as? [String: Any]
      guard let uri = folder ?? workspace?["configPath"] as? String,
        let project = RecentProject(
          uri: uri, isWorkspace: folder == nil, remoteAuthority: entry["remoteAuthority"] as? String),
        seen.insert(project).inserted
      else { continue }
      results.append(project)
    }
    return results
  }
}
