import Foundation
import RillCore

@MainActor
public final class SystemClipboardSyncReplica: ICloudSyncReplica {
  private struct HistoryItem: Codable {
    let payload: RecordPayload
    let createdAt: Date
    let sourceBundleID: String
  }

  private let store: RecordStore
  private let privacy: PrivacyPolicySettingsSource

  public init(store: RecordStore, privacy: PrivacyPolicySettingsSource) {
    self.store = store
    self.privacy = privacy
  }

  public func index() async throws -> [String: String] {
    let catalog = try await store.catalogSnapshot()
    let policy = try privacy.currentSettings()
    var ids: [String: String] = [:]
    for item in catalog.records where item.header.kind != .files && permitted(item.header.provenance, policy) {
      ids[item.id.rawValue.uuidString] = "immutable"
    }
    return ids
  }

  public func contains(_ localID: String) async throws -> Bool {
    guard let uuid = UUID(uuidString: localID) else { return false }
    return try await store.clipboardHistoryHeader(RecordID(uuid)) != nil
  }

  public func validateUpload(_ localID: String, fingerprint: String?) async throws {
    guard let uuid = UUID(uuidString: localID) else { throw ICloudSyncError.invalidData }
    let header = try await store.clipboardHistoryHeader(RecordID(uuid))
    if fingerprint == nil {
      guard header == nil else { throw ICloudSyncError.conflict }
    } else {
      guard let header, header.kind != .files, permitted(header.provenance, try privacy.currentSettings())
      else { throw ICloudSyncError.notReady }
    }
  }

  public func read(_ id: String, matching fingerprint: String) async throws -> Data {
    guard let uuid = UUID(uuidString: id), let record = try await store.record(id: RecordID(uuid))?.record,
      record.payload.kind != .files, let bundle = record.provenance.sourceBundleIdentifier,
      permitted(record.provenance, try privacy.currentSettings())
    else { throw ICloudSyncError.notReady }
    return try ICloudSyncEncoding.encode(HistoryItem(payload: record.payload, createdAt: record.createdAt, sourceBundleID: bundle))
  }

  public func apply(_ body: Data?, id: String, localID: String?) async throws -> (id: String, fingerprint: String)? {
    guard let uuid = UUID(uuidString: id) else { throw ICloudSyncError.invalidData }
    if let body {
      let item = try JSONDecoder().decode(HistoryItem.self, from: body)
      let provenance = RecordProvenance(source: .init(kind: .systemClipboard), sourceBundleIdentifier: item.sourceBundleID)
      guard item.payload.kind != .files else { throw ICloudSyncError.invalidData }
      guard permitted(provenance, try privacy.currentSettings()) else { return nil }
      let record = Record(id: RecordID(uuid), payload: item.payload, provenance: provenance, createdAt: item.createdAt)
      return try await store.importClipboardHistory(record).map { ($0.rawValue.uuidString, "immutable") }
    }
    let key = localID.flatMap(UUID.init(uuidString:)) ?? uuid
    if let record = try await store.record(id: RecordID(key))?.record,
      record.provenance.source.kind == .systemClipboard, record.payload.kind != .files
    {
      try Task.checkCancellation()
      try await store.deleteRecord(record.id, publishMembershipEvents: false)
    }
    return nil
  }

  private func permitted(_ provenance: RecordProvenance, _ policy: PrivacyPolicySettings) -> Bool {
    guard provenance.source.kind == .systemClipboard, let id = provenance.sourceBundleIdentifier, !id.isEmpty else { return false }
    let focus = FocusSnapshot(
      applicationName: provenance.sourceApplicationName, bundleIdentifier: id, processIdentifier: nil, focusedRole: nil, selectedText: "", secureInput: false)
    let context = ContextSnapshot(focus: focus, clipboard: .init(plainText: "", changeCount: 0, captureTags: provenance.captureTags))
    let decision = PrivacyPolicy.evaluate(context: context, processingDestinations: [.cloudText], settings: policy)
    return decision.allowsClipboardCapture && decision.allowsWorkflowCapture && !decision.blocksCloudProcessing
  }
}
