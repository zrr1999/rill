import CloudKit
import Foundation
import RillCore
import Security

public actor CloudKitSyncTransport: ICloudSyncTransport {
  public static let containerID = "iCloud.dev.zrr.Rill"
  private lazy var container = CKContainer(identifier: Self.containerID)
  private static let inlineLimit = 256 * 1_024
  private static let bodyLimit = 96 * 1_024 * 1_024

  // Constructing a CKContainer in an ad-hoc build without the entitlement can
  // terminate the process. Check the actual running signature first.
  public static func available() -> CloudKitSyncTransport? {
    guard let task = SecTaskCreateFromSelf(nil),
      let ids = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
      ids.contains(containerID),
      let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String],
      services.contains("CloudKit")
    else { return nil }
    return CloudKitSyncTransport()
  }

  private init() {}

  public func account() async throws -> String {
    guard try await container.accountStatus() == .available else { throw ICloudSyncError.unavailable }
    return try await container.userRecordID().recordName
  }

  private func zone(_ scope: ICloudSyncScope, account expected: String) async throws -> CKRecordZone.ID {
    try Task.checkCancellation()
    guard try await account() == expected else { throw ICloudSyncError.accountChanged }
    return CKRecordZone.ID(zoneName: "Rill-" + scope.rawValue + "-" + expected, ownerName: CKCurrentUserDefaultName)
  }

  public func changes(in scope: ICloudSyncScope, account: String, since cursor: Data?) async throws -> ICloudSyncPage {
    let id = try await zone(scope, account: account)
    let database = container.privateCloudDatabase
    let token = try cursor.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
    if cursor == nil {
      do { _ = try await database.recordZone(for: id) } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
        _ = try await database.save(CKRecordZone(zoneID: id))
      }
    }
    do {
      let page = try await database.recordZoneChanges(inZoneWith: id, since: token, resultsLimit: 8)
      var changes: [ICloudSyncChange] = []
      for result in page.modificationResultsByID.values {
        let record = try result.get().record
        guard let tag = record.recordChangeTag else { throw ICloudSyncError.invalidData }
        let body = try Self.body(from: record)
        let mutation = (record.encryptedValues["mutation"] as? String).flatMap(UUID.init(uuidString:))
        changes.append(.init(id: record.recordID.recordName, tag: tag, body: body, mutation: mutation))
      }
      for deletion in page.deletions {
        changes.append(.init(id: deletion.recordID.recordName, tag: "removed", body: nil))
      }
      return .init(
        changes: changes, cursor: try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true), more: page.moreComing)
    } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
      return try await changes(in: scope, account: account, since: nil)
    } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
      throw ICloudSyncError.zoneRemoved
    }
  }

  public func save(
    _ body: Data?, id: String, mutation: UUID, replacing tag: String?, in scope: ICloudSyncScope, account: String,
    validate: @escaping @MainActor @Sendable () async throws -> Void
  ) async throws -> String {
    let zoneID = try await zone(scope, account: account)
    let recordID = CKRecord.ID(recordName: id, zoneID: zoneID)
    let database = container.privateCloudDatabase
    let record: CKRecord
    if let tag {
      record = try await database.record(for: recordID)
      guard record.recordChangeTag == tag else { throw ICloudSyncError.conflict }
    } else {
      record = CKRecord(recordType: "RillSyncItem", recordID: recordID)
    }
    var staging: URL?
    defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
    try Self.stage(body, mutation: mutation, on: record, temporaryDirectory: FileManager.default.temporaryDirectory, staging: &staging)
    try Task.checkCancellation()
    guard try await self.account() == account else { throw ICloudSyncError.accountChanged }
    try await validate()
    try Task.checkCancellation()
    let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
    guard let saved = try result.saveResults[recordID]?.get(), let tag = saved.recordChangeTag else { throw ICloudSyncError.invalidData }
    return tag
  }

  static func body(from record: CKRecord) throws -> Data? {
    guard record.recordType == "RillSyncItem",
      let deleted = record.encryptedValues["removed"] as? NSNumber
    else { throw ICloudSyncError.invalidData }
    let body: Data?
    if deleted.boolValue {
      body = nil
    } else if let bytes = record.encryptedValues["body"] as? Data {
      guard bytes.count <= inlineLimit else { throw ICloudSyncError.invalidData }
      body = bytes
    } else if let url = (record["attachment"] as? CKAsset)?.fileURL,
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= bodyLimit
    {
      body = try Data(contentsOf: url, options: .mappedIfSafe)
    } else {
      throw ICloudSyncError.invalidData
    }
    return body
  }

  static func stage(_ body: Data?, mutation: UUID, on record: CKRecord, temporaryDirectory: URL, staging: inout URL?) throws {
    record.encryptedValues["removed"] = NSNumber(value: body == nil)
    record.encryptedValues["mutation"] = mutation.uuidString as NSString
    record.encryptedValues["body"] = nil
    record["attachment"] = nil
    if let body {
      guard body.count <= bodyLimit else { throw ICloudSyncError.invalidData }
      if body.count <= inlineLimit {
        record.encryptedValues["body"] = body as NSData
      } else {
        let dir = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        staging = dir
        let url = dir.appendingPathComponent("asset")
        try body.write(to: url, options: .withoutOverwriting)
        record["attachment"] = CKAsset(fileURL: url)
      }
    }
  }

}
