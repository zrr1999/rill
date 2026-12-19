import Foundation
import RillCore
import SQLite3
import XCTest

@testable import RillPersistence

final class EditorProjectHistoryTests: XCTestCase {
  func testHistoryDecodesOnlySupportedProjectsAndKeepsOrderAndRemoteIdentity() throws {
    let data = Data(
      #"""
      {"entries":[
        {"fileUri":"file:///tmp/notes.txt"},
        {"folderUri":"file:///work/Example%20App/"},
        {"folderUri":"file:///work/./Example%20App"},
        {"folderUri":"vscode-remote://ssh-remote%2Bbuild/home/demo","remoteAuthority":"ssh-remote+build"},
        {"folderUri":"vscode-remote://ssh-remote+build/home/demo/"},
        {"folderUri":"vscode-remote://ssh-remote+other/home/demo"},
        {"workspace":{"configPath":"file:///work/team.code-workspace","id":"one"}},
        {"folderUri":"file:///worktrees/Example%20App"},
        {"folderUri":"file:///"},
        {"folderUri":"vscode-remote://attached-container%2Babc/"},
        {"folderUri":"https://example.org/unrelated"},
        {"folderUri":"vscode-remote://ssh-remote+server/home/demo","remoteAuthority":"ssh-remote+wrong"},
        {"folderUri":"vscode-remote://unsupported+server/home/demo"},
        {"folderUri":"file://other-host/private/project"},
        {"folderUri":"file:///test?query=bad"},
        {"folderUri":"file:///bad%00name"},
        {"folderUri":"file:///bad%2Fname"},
        {"folderUri":"file:///bad%0Aname"},
        {"folderUri":"file:///one/../two"},
        {"workspace":{"configPath":"file:///tmp/document.txt"}},null,42,{}
      ]}
      """#.utf8)
    let projects = try EditorProjectHistory.decode(data)
    XCTAssertEqual(projects.map(\.name), ["Example App", "demo", "demo", "team", "Example App", "/", "/"])
    XCTAssertEqual(projects.compactMap(\.remoteAuthority), ["ssh-remote+build", "ssh-remote+other", "attached-container+abc"])
    XCTAssertEqual(projects.filter(\.isWorkspace).map(\.path), ["/work/team.code-workspace"])
    XCTAssertEqual(projects.first?.localURL?.path, "/work/Example App")
    XCTAssertEqual(projects.compactMap(\.localURL).count, 4)
    XCTAssertThrowsError(try EditorProjectHistory.decode(Data("{}".utf8)))
  }

  func testHexRemoteNamesAreSearchableWithoutRewritingTheOpeningAuthority() throws {
    for (kind, key) in [("ssh-remote", "hostName"), ("attached-container", "containerName")] {
      let fields = try JSONSerialization.data(withJSONObject: [key: "build", "settings": ["other": "opaque"]])
      let authority = kind + "+" + fields.map { String(format: "%02x", $0) }.joined()
      let encoded = try XCTUnwrap(RecentProject(uri: "vscode-remote://\(authority)/workspace"))
      XCTAssertEqual(encoded.remoteName, "build")
      XCTAssertEqual(encoded.remoteAuthority, authority)
      let plain = try XCTUnwrap(RecentProject(uri: "vscode-remote://\(kind)+build/workspace"))
      XCTAssertEqual(plain.remoteName, encoded.remoteName)
      XCTAssertNotEqual(plain, encoded)
    }
  }

  func testCodexReadsOnlyOrderedLocalProjectRootsWithoutFallingBackToThreads() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertThrowsError(try EditorProjectHistory.readCodex(at: url))
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    var handle: OpaquePointer?
    XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
    let db = try XCTUnwrap(handle)
    defer { sqlite3_close(db) }
    let setup = """
      CREATE TABLE projects(id TEXT PRIMARY KEY, position INTEGER);
      CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
      CREATE TABLE threads(cwd TEXT);
      INSERT INTO threads VALUES ('/private/thread');
      INSERT INTO projects VALUES ('a', 1), ('b', 0);
      INSERT INTO project_roots VALUES
        ('a', 0, '/work/Atlas'), ('a', 1, '/other/Atlas'), ('b', 1, '/work/Atlas/'),
        ('b', 0, '/work/中文 + %20?#'), ('a', 2, 'relative'), ('a', 3, 'ssh://host/root'),
        ('a', 4, '//host/path'), ('a', 5, '/one/../two'), ('a', 6, '/bad' || char(0) || 'path'),
        ('deleted', 0, '/orphan');
      """
    XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
    let before = try Data(contentsOf: url)
    let projects = try EditorProjectHistory.readCodex(at: url)
    XCTAssertEqual(projects.map(\.path), ["/work/中文 + %20?#", "/work/Atlas", "/other/Atlas"])
    XCTAssertEqual(projects.dropFirst().first, RecentProject(uri: "file:///work/Atlas"))
    XCTAssertEqual(try Data(contentsOf: url), before)
    XCTAssertEqual(sqlite3_exec(db, "DELETE FROM projects", nil, nil, nil), SQLITE_OK)
    XCTAssertTrue(try EditorProjectHistory.readCodex(at: url).isEmpty)
  }

  func testReadOnlyHistoryIncludesUncheckpointedWALAndNeverRevivesClearedHistory() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    let shared = root.appending(path: "shared.vscdb")
    let legacy = root.appending(path: "legacy.vscdb")
    let locations = [shared, legacy]
    XCTAssertTrue(try EditorProjectHistory.read(locations: locations).isEmpty)
    XCTAssertTrue(try manager.contentsOfDirectory(atPath: root.path).isEmpty)
    func open(_ url: URL) throws -> OpaquePointer {
      var handle: OpaquePointer?
      XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
      let db = try XCTUnwrap(handle)
      XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value BLOB)", nil, nil, nil), SQLITE_OK)
      return db
    }
    let previous = try open(legacy)
    defer { sqlite3_close(previous) }
    XCTAssertEqual(
      sqlite3_exec(
        previous, #"INSERT INTO ItemTable VALUES ('recently.opened','{"entries":[{"folderUri":"file:///legacy"}]}')"#, nil, nil, nil),
      SQLITE_OK)
    let current = try open(shared)
    defer { sqlite3_close(current) }
    XCTAssertEqual(try EditorProjectHistory.read(locations: locations).map(\.name), ["legacy"])
    let insert = #"""
      PRAGMA journal_mode = WAL;
      PRAGMA wal_autocheckpoint = 0;
      INSERT INTO ItemTable VALUES ('history.recentlyOpenedPathsList','{"entries":[{"folderUri":"file:///current"}]}');
      INSERT INTO ItemTable VALUES ('unrelated',x'010203');
      """#
    XCTAssertEqual(sqlite3_exec(current, insert, nil, nil, nil), SQLITE_OK)
    let before = try Data(contentsOf: shared)
    let wal = URL(filePath: shared.path + "-wal")
    let pending = try Data(contentsOf: wal)
    XCTAssertEqual(try EditorProjectHistory.read(locations: locations).map(\.name), ["current"])
    XCTAssertEqual(try Data(contentsOf: shared), before)
    XCTAssertEqual(try Data(contentsOf: wal), pending)
    let clear = #"UPDATE ItemTable SET value='{"entries":[]}' WHERE key='history.recentlyOpenedPathsList'"#
    XCTAssertEqual(sqlite3_exec(current, clear, nil, nil, nil), SQLITE_OK)
    XCTAssertTrue(try EditorProjectHistory.read(locations: locations).isEmpty)
    XCTAssertEqual(sqlite3_exec(current, "UPDATE ItemTable SET value='invalid'", nil, nil, nil), SQLITE_OK)
    XCTAssertThrowsError(try EditorProjectHistory.read(locations: locations))
  }
}
