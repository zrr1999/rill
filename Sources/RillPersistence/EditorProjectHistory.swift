import Foundation
import GRDB
import RillCore

/// Editor-owned storage. Do not run Rill's migrations, key probes or file
/// permission maintenance here. A live read-only connection includes WAL data.
package enum EditorProjectHistory {
  @concurrent
  package static func read(_ editor: ProjectEditor) async throws -> [RecentProject] {
    let manager = FileManager.default
    guard let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { throw CocoaError(.fileNoSuchFile) }
    let locations: [URL] =
      switch editor {
      case .cursor:
        [support.appending(path: "Cursor/User/globalStorage/state.vscdb")]
      case .vsCode:
        [
          manager.homeDirectoryForCurrentUser.appending(path: ".vscode-shared/sharedStorage/state.vscdb"),
          support.appending(path: "Code/User/globalStorage/state.vscdb"),
        ]
      }
    return try read(locations: locations)
  }

  static func read(locations: [URL]) throws -> [RecentProject] {
    var configuration = Configuration()
    configuration.readonly = true
    configuration.prepareDatabase { try $0.execute(sql: "PRAGMA trusted_schema = OFF") }
    for url in locations where FileManager.default.fileExists(atPath: url.path) {
      try Task.checkCancellation()
      let connection = try DatabaseQueue(path: url.path, configuration: configuration)
      let data = try connection.read { database in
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
