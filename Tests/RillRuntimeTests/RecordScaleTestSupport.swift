import Foundation
import RillCore
import RillPersistence
import RillRecords

/// Write the entire fixture in one transaction so the measured store opens with a cold payload cache.
func seedScaleCatalog(
  at database: URL,
  count: Int,
  sourceApplicationName: String,
  payloadAt: (Int) -> RecordPayload
) async throws -> (persistence: SQLitePersistenceStore, payloadBytes: Int) {
  let protector = try AESGCMDataProtector(
    key: Data(repeating: 0x4E, count: AESGCMDataProtector.keyByteCount))
  let persistence = try SQLitePersistenceStore(databaseURL: database, localDataProtector: protector)
  let seed = try await RecordStore().catalogSnapshot()
  let encoder = JSONEncoder()
  var nodes: [RecordCatalogNode] = []
  func node<T: Encodable>(_ kind: RecordCatalogNode.Kind, _ id: String, _ value: T) throws {
    nodes.append(.init(kind: kind, id: id, value: try encoder.encode(value)))
  }
  for collection in seed.collections { try node(.collection, collection.id.description, collection) }
  for rule in seed.captureRules { try node(.captureRule, rule.id.description, rule) }
  for rule in seed.deliveryRules { try node(.deliveryRule, rule.id.description, rule) }
  for buffer in RecordBuffer.defaults { try node(.buffer, buffer.id.description, buffer) }
  try node(.bufferClock, "input-sequence", UInt64(1))

  var order: [RecordID] = []
  var blobs: [RecordGraphPersistenceBlob] = []
  var totalBytes = 0
  for index in 0..<count {
    let payload = payloadAt(index)
    let data: Data =
      switch payload {
      case .text(let text): Data(text.utf8)
      case .image(let data): data
      case .files(let urls): try encoder.encode(urls)
      }
    let record = Record(
      payload: payload,
      provenance: .init(source: .init(kind: .systemClipboard), sourceApplicationName: sourceApplicationName),
      createdAt: Date(timeIntervalSince1970: Double(index)))
    order.append(record.id)
    totalBytes += data.count
    try node(.record, record.id.description, RecordHeader(record: record, byteCount: data.count))
    try node(.metadata, record.id.description, RecordMetadata(recordID: record.id))
    try node(.activity, record.id.description, RecordActivity(recordID: record.id))
    blobs.append(
      .init(
        reference: .init(blobID: UUID(), recordID: record.id, kind: payload.kind, byteCount: data.count),
        payload: data))
  }
  _ = try await persistence.commitRecordCatalog(
    .init(
      expectedRevision: nil,
      manifest: .init(
        nextMembershipOrdinal: 1, recordOrder: order.reversed(),
        collectionOrder: seed.collections.map(\.id)),
      upserts: nodes, removedKeys: [], newPayloadBlobs: blobs, removedPayloadBlobIDs: []))
  return (persistence, totalBytes)
}
