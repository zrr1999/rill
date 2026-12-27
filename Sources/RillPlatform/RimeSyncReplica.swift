import AppKit
import Foundation
import RillCore
import RillInputMethodContracts

@MainActor
public final class RimeSyncReplica: ICloudSyncReplica {
  struct Snapshot: Codable {
    var installation: UUID
    var dictionary: String
    var bytes: Data

    var id: String {
      let hash = ICloudSyncEncoding.fingerprint(Data(dictionary.utf8))
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
      return installation.uuidString + "." + hash
    }
  }

  private let exchange: RimeDictionaryExchange
  private let helper: URL
  private let refresher = RimeHelper()
  var waitForExport: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }
  private nonisolated static let suffix = ".userdb.txt"
  private nonisolated static let limit = 64 * 1_024 * 1_024
  private var snapshots: [String: (URL, String)] = [:]
  private var lastExport: ExportState?

  private struct ExportState: Equatable, Sendable {
    let installation: UUID
    var files: [URL: Date] = [:]
  }

  public init(profile: URL = InputMethodPaths.dataDirectory, helper: URL) {
    exchange = .init(profile: profile)
    self.helper = helper
  }

  public func prepare() async throws {
    guard !RimeProfileInstaller.isUpdatingComponent else { throw ICloudSyncError.notReady }
    let needsRefresh = try await Self.perform { [exchange, lastExport] in
      if let lastExport, Self.exportState(exchange) == lastExport { return false }
      try exchange.requestRefresh()
      return true
    }
    if needsRefresh { try await refresh() }
  }

  public func finish() async throws {
    if exchange.hasRequest {
      try await refresh()
    } else if lastExport == nil {
      // The running input method may have handled the peer notification before finish().
      try await rememberExport()
    }
  }

  @concurrent
  private static func perform<T: Sendable>(_ operation: @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    return try operation()
  }

  private func refresh() async throws {
    lastExport = nil
    guard !RimeProfileInstaller.isUpdatingComponent else { throw ICloudSyncError.notReady }
    if !NSRunningApplication.runningApplications(withBundleIdentifier: InputMethodPaths.bundleIdentifier).isEmpty {
      DistributedNotificationCenter.default().postNotificationName(RimeDictionaryExchange.notification, object: nil, userInfo: nil, deliverImmediately: true)
    } else {
      guard try await refresher.run(helper, arguments: ["--refresh-dictionaries"], timeout: .seconds(30))
      else { throw ICloudSyncError.notReady }
    }
    try await Self.waitForRefresh(exchange, pause: waitForExport)
    try await rememberExport()
  }

  private func rememberExport() async throws {
    lastExport = try await Self.perform { [exchange] in Self.exportState(exchange) }
  }

  // Rime rewrites LevelDB during export. Compare the resulting files, not the
  // inputs to that export. Unknown or changing state must never suppress a refresh.
  private nonisolated static func exportState(_ exchange: RimeDictionaryExchange) -> ExportState? {
    try? exchange.withLock {
      guard !exchange.hasRequest,
        let completed = try exchange.directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      else { return nil }
      var state = ExportState(installation: try exchange.installation())
      let files = FileManager.default
      let databases = try files.contentsOfDirectory(at: exchange.profile, includingPropertiesForKeys: nil).filter { $0.pathExtension == "userdb" }
      let exports = try snapshotFiles(in: exchange, owner: state.installation)

      // Removing the request changes sync/'s mtime. A later edit belongs to the
      // next export, even when it arrives before the host sees the acknowledgement.
      let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .attributeModificationDateKey]
      for source in databases + exports {
        let info = try source.resourceValues(forKeys: keys)
        guard info.isSymbolicLink == false, let changed = info.attributeModificationDate, changed <= completed else { return nil }
        state.files[source] = changed
        if info.isRegularFile == true { continue }
        guard info.isDirectory == true else { return nil }
        for file in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys)) {
          let values = try file.resourceValues(forKeys: keys)
          guard values.isRegularFile == true, values.isSymbolicLink == false,
            let changed = values.attributeModificationDate, changed <= completed
          else { return nil }
          state.files[file] = changed
        }
      }
      return state
    }
  }

  // Posting the notification does not finish the export. The input method removes
  // the request after the dictionary is ready. Avoid racing its nonblocking lock.
  @concurrent
  private static func waitForRefresh(_ exchange: RimeDictionaryExchange, pause: @Sendable () async throws -> Void) async throws {
    for _ in 0..<50 {
      try Task.checkCancellation()
      guard exchange.hasRequest else { return }
      try await pause()
    }
    try Task.checkCancellation()
    if exchange.hasRequest { throw ICloudSyncError.waitingForInputMethod }
  }

  private nonisolated static func snapshotFiles(in exchange: RimeDictionaryExchange, owner: UUID) throws -> [URL] {
    let directory = exchange.directory.appendingPathComponent("rill-" + owner.uuidString.lowercased(), isDirectory: true)
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    try checkDirectory(directory)
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasSuffix(suffix) }
  }

  public func index() async throws -> [String: String] {
    let exchange = exchange
    snapshots = try await Self.perform {
      let own = try exchange.installation()
      return try exchange.withLock {
        var result: [String: (URL, String)] = [:]
        for url in try Self.snapshotFiles(in: exchange, owner: own) {
          let snapshot = try Self.snapshot(at: url, owner: own)
          result[snapshot.id] = (url, ICloudSyncEncoding.fingerprint(snapshot.bytes))
        }
        return result
      }
    }
    return snapshots.mapValues { $0.1 }
  }

  public func read(_ id: String, matching fingerprint: String) async throws -> Data {
    guard let (url, _) = snapshots[id] else { throw ICloudSyncError.conflict }
    let exchange = exchange
    return try await Self.perform {
      let snapshot = try exchange.withLock { try Self.snapshot(at: url, owner: exchange.installation()) }
      guard snapshot.id == id, ICloudSyncEncoding.fingerprint(snapshot.bytes) == fingerprint else { throw ICloudSyncError.conflict }
      return try ICloudSyncEncoding.encode(snapshot)
    }
  }

  public func contains(_ localID: String) async throws -> Bool {
    // Empty or temporarily missing exports do not delete another Mac's words.
    try localID.hasPrefix(exchange.installation().uuidString + ".")
  }

  public func validateUpload(_ localID: String, fingerprint: String?) async throws {
    guard let fingerprint else { throw ICloudSyncError.conflict }
    _ = try await read(localID, matching: fingerprint)
  }

  public func apply(_ body: Data?, id: String, localID: String?) async throws -> (id: String, fingerprint: String)? {
    // Each installation owns its exports. Received snapshots are Rime merge
    // inputs; deleting one device's export must not erase learned local words.
    guard let body else { return nil }
    let exchange = exchange
    let local: (id: String, fingerprint: String)? = try await Self.perform {
      let snapshot = try JSONDecoder().decode(Snapshot.self, from: body)
      try Self.validate(snapshot)
      guard id == snapshot.id else { throw ICloudSyncError.invalidData }
      if try exchange.installation() == snapshot.installation {
        return (id, ICloudSyncEncoding.fingerprint(snapshot.bytes))
      }
      try exchange.withLock {
        try Task.checkCancellation()
        let directory = exchange.directory.appendingPathComponent("rill-" + snapshot.installation.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.checkDirectory(directory)
        let file = directory.appendingPathComponent(snapshot.dictionary + Self.suffix)
        try snapshot.bytes.write(to: file, options: .atomic)
      }
      // A running composition is left alone. The input method handles the
      // marker after its last session closes, or the next background pass.
      try exchange.requestRefresh()
      DistributedNotificationCenter.default().postNotificationName(RimeDictionaryExchange.notification, object: nil, userInfo: nil, deliverImmediately: true)
      return nil
    }
    if local == nil { lastExport = nil }
    return local
  }

  private nonisolated static func checkDirectory(_ url: URL) throws {
    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    guard values.isDirectory == true, values.isSymbolicLink == false else { throw ICloudSyncError.invalidData }
  }

  private nonisolated static func snapshot(at url: URL, owner: UUID) throws -> Snapshot {
    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size <= limit
    else { throw ICloudSyncError.invalidData }
    let item = Snapshot(installation: owner, dictionary: String(url.lastPathComponent.dropLast(suffix.count)), bytes: try Data(contentsOf: url))
    try validate(item)
    return item
  }

  private nonisolated static func validate(_ item: Snapshot) throws {
    let name = item.dictionary
    guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 128,
      name.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains),
      item.bytes.count <= limit, let text = String(data: item.bytes, encoding: .utf8)
    else { throw ICloudSyncError.invalidData }
    // librime selects the destination from embedded metadata, not the filename.
    let names = text.split(separator: "\n").filter { $0.hasPrefix("#@/db_name\t") }
    guard names.count == 1, names[0] == "#@/db_name\t" + name || names[0] == "#@/db_name\t" + name + ".userdb"
    else { throw ICloudSyncError.invalidData }
  }
}
