import CloudKit
import Foundation
import Testing
@testable import RillPlatform

struct CloudKitSyncRecordTests {
  @Test func encryptedFieldsAssetAndDeletionRoundTripThroughCloudKitRecords() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let record = CKRecord(recordType: "RillSyncItem")
    let text = Data("test clipboard content".utf8), mutation = UUID()
    var staging: URL?
    try CloudKitSyncTransport.stage(text, mutation: mutation, on: record, temporaryDirectory: root, staging: &staging)
    #expect(staging == nil)
    #expect(record.encryptedValues["body"] as? Data == text)
    #expect(try CloudKitSyncTransport.body(from: record) == text)
    let bytes = Data(repeating: 42, count: 400_000)
    try CloudKitSyncTransport.stage(bytes, mutation: mutation, on: record, temporaryDirectory: root, staging: &staging)
    #expect(record.encryptedValues["body"] == nil)
    #expect(record["attachment"] is CKAsset)
    #expect(try CloudKitSyncTransport.body(from: record) == bytes)
    try CloudKitSyncTransport.stage(nil, mutation: mutation, on: record, temporaryDirectory: root, staging: &staging)
    #expect(record["attachment"] == nil)
    #expect(record.encryptedValues["body"] == nil)
    #expect(try CloudKitSyncTransport.body(from: record) == nil)
  }
}
