import Darwin
import Foundation
import RillCore
import RillDomainTestSupport
import RillInputMethodContracts
import RillPersistence
@testable import RillPlatform
import RillRecords
import Testing

@MainActor
struct ICloudSyncReplicaTests {
  @Test func clipboardRoundTripKeepsExcludedAndFileDataLocalAndPropagatesDeletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func database(for device: UInt8) throws -> SQLitePersistenceStore {
      let protector = try AESGCMDataProtector(key: Data(repeating: device, count: AESGCMDataProtector.keyByteCount))
      return try SQLitePersistenceStore(databaseURL: root.appendingPathComponent("device-\(device).sqlite"), localDataProtector: protector)
    }
    let cloud = TestICloudTransport(), senderSettings = try database(for: 1), receiverSettings = try database(for: 2)
    let a = RecordStore(persistence: senderSettings), b = RecordStore(persistence: receiverSettings)
    let policy = PrivacyPolicySettingsSource(initialSettings: .init(sensitiveAppRules: [.init(bundleIdentifier: "test.private")]))
    let first = SystemClipboardSyncReplica(store: a, privacy: policy)
    let second = SystemClipboardSyncReplica(store: b, privacy: policy)
    let sender = ICloudSyncSession(transport: cloud, settings: senderSettings)
    func add(_ payload: RecordPayload, source: String, tags: [SystemClipboardCaptureTag] = []) async throws -> RecordID {
      try await a.ingest(
        .init(
          payload: payload,
          provenance: .init(
            source: .init(kind: .systemClipboard),
            sourceBundleIdentifier: source, captureTags: tags)), into: []
      ).record.id
    }
    let text = try await add(.text("Two Macs"), source: "test.editor")
    let png = try await add(.image(Data([1, 2, 3])), source: "test.editor")
    _ = try await add(.files([URL(fileURLWithPath: "/tmp/synthetic")]), source: "test.editor")
    _ = try await add(.text("private"), source: "test.private")
    _ = try await add(.text("excluded"), source: "test.editor", tags: [.excludeFromWorkflowCapture])
    let localCopy = try await b.ingest(
      .init(payload: .text("Two Macs"), provenance: .init(source: .init(kind: .systemClipboard), sourceBundleIdentifier: "test.editor")),
      into: []
    ).record.id
    await cloud.loseNextSaveResponse()
    await #expect(throws: ICloudSyncError.self) { try await sender.run(.clipboard, replica: first, account: "test-account") }
    try await sender.run(.clipboard, replica: first, account: "test-account")
    let receiver = ICloudSyncSession(transport: cloud, settings: receiverSettings)
    try await receiver.run(.clipboard, replica: second, account: "test-account")
    #expect(try await b.catalogSnapshot().records.count == 2)
    #expect(try await b.record(id: localCopy)?.record.payload == .text("Two Macs"))
    #expect(try await b.record(id: png)?.memberships.isEmpty == true)
    try await a.deleteRecord(text)
    try await sender.run(.clipboard, replica: first, account: "test-account")
    let reopened = try database(for: 2), restored = RecordStore(persistence: reopened)
    try await ICloudSyncSession(transport: cloud, settings: reopened).run(
      .clipboard, replica: SystemClipboardSyncReplica(store: restored, privacy: policy), account: "test-account")
    #expect(try await restored.record(id: localCopy) == nil)
    #expect(try await restored.record(id: png) != nil)
    #expect(await cloud.count(.clipboard) == 3)
  }

  private func profile(_ id: UUID, in root: URL) throws -> URL {
    let dir = root.appendingPathComponent(id.uuidString)
    let sync = dir.appendingPathComponent("sync")
    let own = sync.appendingPathComponent("rill-" + id.uuidString.lowercased())
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    try "installation_id: 'rill-\(id.uuidString.lowercased())'\nsync_dir: '\(sync.path)'\n".write(
      to: dir.appendingPathComponent("installation.yaml"), atomically: true, encoding: .utf8)
    try Data("#@/db_name\tpinyin_simp\nni \t你\tc=1 d=1 t=1\n".utf8).write(to: own.appendingPathComponent("pinyin_simp.userdb.txt"))
    try Data("private configuration".utf8).write(to: own.appendingPathComponent("default.custom.yaml"))
    return dir
  }

  private func peerSnapshot() -> RimeSyncReplica.Snapshot {
    .init(installation: UUID(), dictionary: "pinyin_simp", bytes: Data("#@/db_name\tpinyin_simp\nhao \t好\tc=1 d=1 t=1\n".utf8))
  }

  @Test func idleRimeSyncStillPullsAndMergesPeerDictionaries() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let local = try profile(UUID(), in: root)
    let exchange = RimeDictionaryExchange(profile: local)
    let replica = RimeSyncReplica(profile: local, helper: URL(fileURLWithPath: "/usr/bin/true"))
    let cloud = TestICloudTransport()
    let settings = try SQLitePersistenceStore(
      databaseURL: root.appendingPathComponent("settings.sqlite"),
      localDataProtector: AESGCMDataProtector(key: Data(repeating: 1, count: AESGCMDataProtector.keyByteCount)))
    let session = ICloudSyncSession(transport: cloud, settings: settings)
    replica.waitForExport = { try exchange.handleRequest { true } }
    try await session.run(.rime, replica: replica, account: "test-account")
    replica.waitForExport = { throw ICloudSyncError.waitingForInputMethod }
    try await session.run(.rime, replica: replica, account: "test-account")
    #expect(await cloud.count(.rime) == 1)

    let snapshot = peerSnapshot()
    _ = try await cloud.save(
      ICloudSyncEncoding.encode(snapshot), id: snapshot.id, mutation: UUID(), replacing: nil, in: .rime, account: "test-account", validate: {})
    let incoming = exchange.directory.appendingPathComponent("rill-\(snapshot.installation.uuidString.lowercased())/pinyin_simp.userdb.txt")
    replica.waitForExport = { try exchange.handleRequest { FileManager.default.fileExists(atPath: incoming.path) } }
    try await session.run(.rime, replica: replica, account: "test-account")
    #expect(try Data(contentsOf: incoming) == snapshot.bytes)
    #expect(!exchange.hasRequest)
  }

  @Test func rimeExportsChangesInsideUserDatabaseAndRetriesPendingWork() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID(), local = try profile(id, in: root)
    let database = local.appendingPathComponent("pinyin_simp.userdb")
    try FileManager.default.createDirectory(at: database, withIntermediateDirectories: false)
    let log = database.appendingPathComponent("000001.log")
    try Data([1]).write(to: log)
    let exchange = RimeDictionaryExchange(profile: local)
    let replica = RimeSyncReplica(profile: local, helper: URL(fileURLWithPath: "/usr/bin/true"))
    replica.waitForExport = { try exchange.handleRequest { true } }
    try await replica.prepare()
    replica.waitForExport = { throw ICloudSyncError.waitingForInputMethod }
    try await replica.prepare()
    try Data([2]).write(to: log)
    await #expect(throws: ICloudSyncError.waitingForInputMethod) { try await replica.prepare() }
    #expect(exchange.hasRequest)
    replica.waitForExport = { try exchange.handleRequest { true } }
    try await replica.prepare()
    #expect(!exchange.hasRequest)
    try exchange.requestRefresh()
    try await replica.prepare()
    #expect(!exchange.hasRequest)

    let own = exchange.directory.appendingPathComponent("rill-" + id.uuidString.lowercased())
    replica.waitForExport = { throw ICloudSyncError.waitingForInputMethod }
    try Data([3]).write(to: own.appendingPathComponent("default.custom.yaml"))
    try await replica.prepare()
    try FileManager.default.removeItem(at: own.appendingPathComponent("pinyin_simp.userdb.txt"))
    await #expect(throws: ICloudSyncError.waitingForInputMethod) { try await replica.prepare() }
  }

  @Test(arguments: [false, true])
  func rimeOnlyReexportsEditsAfterAnEarlyPeerMerge(editedAfterMerge: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let local = try profile(UUID(), in: root)
    let exchange = RimeDictionaryExchange(profile: local)
    let replica = RimeSyncReplica(profile: local, helper: URL(fileURLWithPath: "/usr/bin/true"))
    replica.waitForExport = { try exchange.handleRequest { true } }
    try await replica.prepare()
    let peer = peerSnapshot()
    _ = try await replica.apply(ICloudSyncEncoding.encode(peer), id: peer.id, localID: nil)
    let database = local.appendingPathComponent("pinyin_simp.userdb")
    try exchange.handleRequest { FileManager.default.createFile(atPath: database.path, contents: Data([1])) }
    if editedAfterMerge { try Data([2]).write(to: database) }
    try await replica.finish()

    replica.waitForExport = { throw ICloudSyncError.waitingForInputMethod }
    if editedAfterMerge {
      await #expect(throws: ICloudSyncError.waitingForInputMethod) { try await replica.prepare() }
    } else {
      try await replica.prepare()
    }
    #expect(exchange.hasRequest == editedAfterMerge)
  }

  @Test func rimeExchangesOnlyValidatedDictionarySnapshots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let firstID = UUID(), source = try profile(firstID, in: root), destination = try profile(UUID(), in: root)
    let helper = URL(fileURLWithPath: "/usr/bin/true")
    let first = RimeSyncReplica(profile: source, helper: helper)
    let second = RimeSyncReplica(profile: destination, helper: helper)
    let entries = try await first.index()
    #expect(entries.count == 1)
    let key = try #require(entries.keys.first)
    let fingerprint = try #require(entries[key])
    let data = try await first.read(key, matching: fingerprint)
    #expect(try await first.contains(key))
    #expect(try await !second.contains(key))
    try await first.validateUpload(key, fingerprint: fingerprint)
    #expect(try await first.apply(data, id: key, localID: nil)?.fingerprint == fingerprint)
    _ = try await second.apply(data, id: key, localID: nil)
    let imported = destination.appendingPathComponent("sync/rill-" + firstID.uuidString.lowercased())
    #expect(try FileManager.default.contentsOfDirectory(atPath: imported.path) == ["pinyin_simp.userdb.txt"])
    #expect(try await second.index().count == 1)
    let exchange = RimeDictionaryExchange(profile: destination)
    #expect(exchange.hasRequest)
    second.waitForExport = {}
    await #expect(throws: ICloudSyncError.waitingForInputMethod) { try await second.finish() }
    #expect(throws: CocoaError.self) { try exchange.handleRequest { false } }
    #expect(exchange.hasRequest)
    second.waitForExport = { throw CancellationError() }
    await #expect(throws: CancellationError.self) { try await second.prepare() }
    #expect(exchange.hasRequest)
    second.waitForExport = { try exchange.handleRequest { true } }
    try await second.prepare()
    #expect(!exchange.hasRequest)
    try await second.finish()
    #expect(!exchange.hasRequest)
    let wrong = source.appendingPathComponent("sync/rill-" + firstID.uuidString.lowercased() + "/pinyin_simp.userdb.txt")
    try Data("#@/db_name\tother_dictionary\n".utf8).write(to: wrong)
    await #expect(throws: ICloudSyncError.self) { try await first.index() }
  }

  @Test(arguments: [false, true])
  func dictionaryExchangeReleasesItsLockEvenWithAnInheritedDescriptor(actionThrows: Bool) throws {
    enum ActionFailure: Error { case stopped }
    let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: profile) }
    try Data().write(to: profile.appendingPathComponent("installation.yaml"))
    let exchange = RimeDictionaryExchange(profile: profile)
    var inherited: Int32 = -1
    defer { if inherited >= 0 { close(inherited) } }

    func holdDescriptor() throws {
      inherited = try duplicateRimeLock(at: exchange.directory.appendingPathComponent(".rill-exchange-lock"))
      #expect(throws: CocoaError(.fileLocking)) { try exchange.withLock {} }
      if actionThrows { throw ActionFailure.stopped }
    }

    if actionThrows {
      #expect(throws: ActionFailure.stopped) { try exchange.withLock(holdDescriptor) }
    } else {
      try exchange.withLock(holdDescriptor)
    }
    try exchange.withLock {}
  }
}
