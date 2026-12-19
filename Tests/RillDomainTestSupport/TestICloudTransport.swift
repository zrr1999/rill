import Foundation
import RillCore

package actor TestICloudTransport: ICloudSyncTransport {
  private var user = "test-account"
  private var log: [ICloudSyncScope: [ICloudSyncChange]] = [:]
  package private(set) var accountReads = 0
  private var loseResponse = false

  package init() {}

  package func loseNextSaveResponse() { loseResponse = true }
  package func switchAccount() { user = "other-account" }
  package func account() -> String {
    accountReads += 1
    return user
  }

  package func changes(in scope: ICloudSyncScope, account: String, since cursor: Data?) throws -> ICloudSyncPage {
    guard account == user else { throw ICloudSyncError.accountChanged }
    let start = cursor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
    let entries = log[scope, default: []]
    let end = min(start + 2, entries.count)
    return .init(changes: Array(entries[start..<end]), cursor: Data(String(end).utf8), more: end < entries.count)
  }

  package func save(
    _ body: Data?, id: String, mutation: UUID, replacing tag: String?, in scope: ICloudSyncScope, account: String,
    validate: @escaping @MainActor @Sendable () async throws -> Void
  ) async throws -> String {
    try await validate()
    guard account == user else { throw ICloudSyncError.accountChanged }
    guard log[scope]?.last(where: { $0.id == id })?.tag == tag else { throw ICloudSyncError.conflict }
    let newTag = String(log[scope, default: []].count + 1)
    log[scope, default: []].append(.init(id: id, tag: newTag, body: body, mutation: mutation))
    if loseResponse {
      loseResponse = false
      throw ICloudSyncError.unavailable
    }
    return newTag
  }

  package func count(_ scope: ICloudSyncScope) -> Int { log[scope, default: []].count }
}
