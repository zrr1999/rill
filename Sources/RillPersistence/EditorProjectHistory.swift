import Darwin
import Foundation
import GRDB
import RillCore
import Synchronization

/// Editor-owned storage. Do not run Rill's migrations, key probes or file
/// permission maintenance here. A live read-only connection includes WAL data.
package enum EditorProjectHistory {
  private struct StatStamp: Equatable, Sendable {
    let dev: Int32
    let ino: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func measure(path: String) -> Self? {
      var info = stat()
      guard lstat(path, &info) == 0 else { return nil }
      return Self(
        dev: info.st_dev,
        ino: info.st_ino,
        mtimeSec: info.st_mtimespec.tv_sec,
        mtimeNsec: info.st_mtimespec.tv_nsec,
        size: info.st_size
      )
    }
  }

  private struct DatabaseStamp: Equatable, Sendable {
    let main: StatStamp
    let wal: StatStamp?
    let journal: StatStamp?

    static func measure(at url: URL) -> Self? {
      let path = url.path
      guard let main = StatStamp.measure(path: path) else { return nil }
      return Self(
        main: main,
        wal: StatStamp.measure(path: path + "-wal"),
        journal: StatStamp.measure(path: path + "-journal")
      )
    }
  }

  private struct CachedHistory: Sendable {
    let stamp: DatabaseStamp
    let projects: [RecentProject]?
  }

  private static let cache = Mutex<[String: CachedHistory]>([:])
  private static let cacheLimit = 16

  private static func cachedProjects(for path: String, stamp: DatabaseStamp) -> CachedHistory? {
    cache.withLock { storage in
      guard let entry = storage[path], entry.stamp == stamp else { return nil }
      return entry
    }
  }

  private static func store(_ projects: [RecentProject]?, for path: String, stamp: DatabaseStamp) {
    cache.withLock { storage in
      if storage.count >= cacheLimit, storage[path] == nil {
        storage.removeAll(keepingCapacity: true)
      }
      storage[path] = CachedHistory(stamp: stamp, projects: projects)
    }
  }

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
    if let stamp = DatabaseStamp.measure(at: url),
      let cached = cachedProjects(for: url.path, stamp: stamp),
      let projects = cached.projects
    {
      return projects
    }
    let stampBeforeRead = DatabaseStamp.measure(at: url)
    let projects = try connection(at: url).read { database in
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
    if let stampAfterRead = DatabaseStamp.measure(at: url), stampAfterRead == stampBeforeRead {
      store(projects, for: url.path, stamp: stampAfterRead)
    }
    return projects
  }

  static func read(locations: [URL]) throws -> [RecentProject] {
    for url in locations {
      guard let stampBeforeRead = DatabaseStamp.measure(at: url) else { continue }
      if let cached = cachedProjects(for: url.path, stamp: stampBeforeRead) {
        if let projects = cached.projects {
          return projects
        }
        continue
      }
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
      let decoded = try data.map(decode)
      if let stampAfterRead = DatabaseStamp.measure(at: url), stampAfterRead == stampBeforeRead {
        store(decoded, for: url.path, stamp: stampAfterRead)
      }
      if let decoded { return decoded }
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
