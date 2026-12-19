import CryptoKit
import Foundation

public enum ICloudSyncScope: String, Codable, CaseIterable, Sendable {
  case clipboard, vocabulary, rime

  public var checkpointKey: AppSettingKey {
    switch self {
    case .clipboard: .iCloudClipboardCheckpoint
    case .vocabulary: .iCloudVocabularyCheckpoint
    case .rime: .iCloudRimeCheckpoint
    }
  }
}

public enum ICloudSyncError: Error { case unavailable, accountChanged, zoneRemoved, waitingForInputMethod, conflict, invalidData, notReady }

public struct ICloudSyncChange: Sendable {
  public let id: String
  public let tag: String
  public let body: Data?
  public let mutation: UUID?

  public init(id: String, tag: String, body: Data?, mutation: UUID? = nil) {
    self.id = id
    self.tag = tag
    self.body = body
    self.mutation = mutation
  }
}

public struct ICloudSyncPage: Sendable {
  public let changes: [ICloudSyncChange]
  public let cursor: Data
  public let more: Bool

  public init(changes: [ICloudSyncChange], cursor: Data, more: Bool) {
    self.changes = changes
    self.cursor = cursor
    self.more = more
  }
}

public protocol ICloudSyncTransport: Sendable {
  func account() async throws -> String
  func changes(in scope: ICloudSyncScope, account: String, since cursor: Data?) async throws -> ICloudSyncPage
  func save(
    _ body: Data?, id: String, mutation: UUID, replacing tag: String?, in scope: ICloudSyncScope, account: String,
    validate: @escaping @MainActor @Sendable () async throws -> Void
  ) async throws -> String
}

// A nil local ID means this device does not own that item (for example another
// installation's Rime snapshot). Its absence must never become a cloud deletion.
@MainActor
public protocol ICloudSyncReplica: AnyObject {
  func prepare() async throws
  func finish() async throws
  func index() async throws -> [String: String]
  func contains(_ localID: String) async throws -> Bool
  func validateUpload(_ localID: String, fingerprint: String?) async throws
  func read(_ id: String, matching fingerprint: String) async throws -> Data
  func apply(_ body: Data?, id: String, localID: String?) async throws -> (id: String, fingerprint: String)?
}

public extension ICloudSyncReplica {
  func prepare() async throws {}
  func finish() async throws {}
  func contains(_ localID: String) async throws -> Bool { try await index()[localID] != nil }
  func validateUpload(_ localID: String, fingerprint: String?) async throws {
    if let fingerprint {
      guard try await index()[localID] == fingerprint else { throw ICloudSyncError.conflict }
    } else {
      guard !(try await contains(localID)) else { throw ICloudSyncError.conflict }
    }
    try Task.checkCancellation()
  }
}

public enum ICloudSyncEncoding {
  public static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }

  public static func fingerprint(_ data: Data) -> String {
    Data(SHA256.hash(data: data)).base64EncodedString()
  }
}

private struct ICloudSyncCheckpoint: Codable {
  struct Intent: Codable {
    var mutation: UUID
    var localID: String
    var fingerprint: String?
  }
  struct Entry: Codable {
    var tag: String
    var localID: String?
    var fingerprint: String?
    var deleted: Bool
  }

  var account: String
  var cursor: Data?
  var entries: [String: Entry] = [:]
  var pending: [String: Intent] = [:]
}

// Pull before publishing offline edits. Concurrent edits to the same entry use
// the accepted server version. A deletion wins over an offline edit. Different
// entries, including words in the same collection, merge independently.
@MainActor
public struct ICloudSyncSession {
  let transport: any ICloudSyncTransport
  let settings: any SettingsStore

  public init(transport: any ICloudSyncTransport, settings: any SettingsStore) {
    self.transport = transport
    self.settings = settings
  }

  public func run(_ scope: ICloudSyncScope, replica: any ICloudSyncReplica, account: String) async throws {
    try Task.checkCancellation()
    var state = ICloudSyncCheckpoint(account: account)
    if let json = try await settings.string(forKey: scope.checkpointKey) {
      let saved = try JSONDecoder().decode(ICloudSyncCheckpoint.self, from: Data(json.utf8))
      if saved.account == account { state = saved }
    }
    try await replica.prepare()
    var more: Bool
    repeat {
      try Task.checkCancellation()
      let page = try await transport.changes(in: scope, account: account, since: state.cursor)
      try Task.checkCancellation()
      guard try await transport.account() == account else { throw ICloudSyncError.accountChanged }
      for change in page.changes {
        try Task.checkCancellation()
        let base = state.entries[change.id]
        // The server can accept a write before the response reaches this Mac.
        // Acknowledge that exact write without replaying an older body over
        // an edit or a deletion made locally in the meantime.
        if let intent = state.pending[change.id], intent.mutation == change.mutation {
          state.entries[change.id] = .init(
            tag: change.tag, localID: intent.fingerprint == nil ? nil : intent.localID,
            fingerprint: intent.fingerprint, deleted: change.body == nil)
          state.pending.removeValue(forKey: change.id)
          continue
        }
        if base?.tag == change.tag { continue }
        let localID = base?.localID ?? change.id
        // A locally removed item may already have an update waiting in the
        // cloud. Retain the removal and send it against the newly fetched tag.
        if change.body != nil, base?.fingerprint != nil, !(try await replica.contains(localID)) {
          state.entries[change.id]?.tag = change.tag
          continue
        }
        let applied = try await replica.apply(change.body, id: change.id, localID: base?.localID)
        state.entries[change.id] = .init(
          tag: change.tag, localID: applied?.id,
          fingerprint: applied?.fingerprint, deleted: change.body == nil)
      }
      if state.cursor != page.cursor || !page.changes.isEmpty {
        state.cursor = page.cursor
        try await persist(state, key: scope.checkpointKey)
      }
      more = page.more
    } while more

    // Re-read after network suspension so an edit made while pulling is sent
    // from its current owner. Payloads are fetched one at a time on demand.
    let local = try await replica.index()
    var untracked = Set(local.keys)
    var pending: [(cloud: String, local: String, fingerprint: String?)] = []
    for (id, entry) in state.entries {
      guard let localID = entry.localID else { continue }
      untracked.remove(localID)
      if !entry.deleted, local[localID] != entry.fingerprint {
        pending.append((id, localID, local[localID]))
      }
    }
    pending += untracked.sorted().compactMap { id in
      guard state.entries[id]?.deleted != true else { return nil }
      return (id, id, local[id])
    }
    for (offset, change) in pending.enumerated() {
      try Task.checkCancellation()
      if offset.isMultiple(of: 32) {
        state.pending.removeAll()
        for item in pending[offset..<min(offset + 32, pending.count)] {
          state.pending[item.cloud] = .init(mutation: UUID(), localID: item.local, fingerprint: item.fingerprint)
        }
        try await persist(state, key: scope.checkpointKey)
      }
      guard let intent = state.pending[change.cloud] else { throw ICloudSyncError.invalidData }
      let body: Data?
      if let fingerprint = change.fingerprint {
        body = try await replica.read(change.local, matching: fingerprint)
      } else {
        // A missing item is a delete only if it is still missing at send time.
        guard !(try await replica.contains(change.local)) else { continue }
        body = nil
      }
      try Task.checkCancellation()
      let tag = try await transport.save(
        body, id: change.cloud, mutation: intent.mutation, replacing: state.entries[change.cloud]?.tag, in: scope, account: account
      ) {
        try await replica.validateUpload(change.local, fingerprint: change.fingerprint)
      }
      state.entries[change.cloud] = .init(
        tag: tag, localID: body == nil ? nil : change.local,
        fingerprint: change.fingerprint, deleted: body == nil)
      state.pending.removeValue(forKey: change.cloud)
      if offset % 32 == 31 { try await persist(state, key: scope.checkpointKey) }
    }
    if !pending.isEmpty { try await persist(state, key: scope.checkpointKey) }
    try await replica.finish()
  }

  private func persist(_ state: ICloudSyncCheckpoint, key: AppSettingKey) async throws {
    try Task.checkCancellation()
    try await settings.setString(String(decoding: try ICloudSyncEncoding.encode(state), as: UTF8.self), forKey: key)
  }
}
