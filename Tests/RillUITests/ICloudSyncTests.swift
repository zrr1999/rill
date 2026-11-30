import AppKit
import RillCore
import RillInputMethodContracts
import RillPlatform
import RillRecords
import SwiftUI
import Testing
@testable import RillUI

actor TestCloud: ICloudSyncTransport {
  var user = "test-account"
  private var log: [ICloudSyncScope: [ICloudSyncChange]] = [:]
  private(set) var accountReads = 0
  private var loseResponse = false
  func loseNextSaveResponse() { loseResponse = true }
  func switchAccount() { user = "other-account" }
  func account() -> String {
    accountReads += 1
    return user
  }

  func changes(in scope: ICloudSyncScope, account: String, since cursor: Data?) throws -> ICloudSyncPage {
    guard account == user else { throw ICloudSyncError.accountChanged }
    let start = cursor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
    let entries = log[scope, default: []]
    let end = min(start + 2, entries.count)
    return .init(changes: Array(entries[start..<end]), cursor: Data(String(end).utf8), more: end < entries.count)
  }

  func save(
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

  func count(_ scope: ICloudSyncScope) -> Int { log[scope, default: []].count }
}

@MainActor
struct ICloudSyncTests {
  @Test func clipboardRoundTripKeepsExcludedAndFileDataLocalAndPropagatesDeletion() async throws {
    let cloud = TestCloud()
    let a = RecordStore(), b = RecordStore()
    let policy = PrivacyPolicySettingsSource(initialSettings: .init(sensitiveAppRules: [.init(bundleIdentifier: "test.private")]))
    let first = SystemClipboardSyncReplica(store: a, privacy: policy)
    let second = SystemClipboardSyncReplica(store: b, privacy: policy)
    let sender = ICloudSyncSession(transport: cloud, settings: UITestSettingsStore())
    let receiverSettings = UITestSettingsStore()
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
    try await sender.run(.clipboard, replica: first, account: "test-account")
    let receiver = ICloudSyncSession(transport: cloud, settings: receiverSettings)
    try await receiver.run(.clipboard, replica: second, account: "test-account")
    #expect(try await b.catalogSnapshot().records.count == 2)
    #expect(try await b.record(id: text)?.record.payload == .text("Two Macs"))
    #expect(try await b.record(id: png)?.memberships.isEmpty == true)
    try await a.deleteRecord(text)
    try await sender.run(.clipboard, replica: first, account: "test-account")
    // Recreate the consumer with its durable checkpoint, as after an offline restart.
    try await ICloudSyncSession(transport: cloud, settings: receiverSettings).run(.clipboard, replica: second, account: "test-account")
    #expect(try await b.record(id: text) == nil)
    #expect(try await b.record(id: png) != nil)
    #expect(await cloud.count(.clipboard) == 3)
  }

  @Test func vocabularyMergesIndependentOfflineChangesAndHonorsDeletion() async throws {
    let cloud = TestCloud(), a = UITestSettingsStore(), b = UITestSettingsStore()
    let first = makeHarness(settingsStore: a).model, second = makeHarness(settingsStore: b).model
    await first.waitForInitialVoiceConfiguration()
    await second.waitForInitialVoiceConfiguration()
    let sender = ICloudSyncSession(transport: cloud, settings: a), receiver = ICloudSyncSession(transport: cloud, settings: b)
    let one = VocabularyRule(pattern: "troph", replacement: "Troph")
    let two = VocabularyRule(pattern: "spore", replacement: "Spore")
    #expect(first.vocabulary.saveVocabularyCorrectionRule(one) == .created(ruleID: one.id))
    #expect(second.vocabulary.saveVocabularyCorrectionRule(two) == .created(ruleID: two.id))
    try await sender.run(.vocabulary, replica: first.vocabulary, account: "test-account")
    try await receiver.run(.vocabulary, replica: second.vocabulary, account: "test-account")
    try await sender.run(.vocabulary, replica: first.vocabulary, account: "test-account")
    #expect(Set(first.vocabulary.vocabularyRules.map(\.id)) == [one.id, two.id])
    second.vocabulary.deleteVocabularyRule(one.id)
    first.vocabulary.setVocabularyRuleEnabled(one.id, isEnabled: false)
    try await sender.run(.vocabulary, replica: first.vocabulary, account: "test-account")
    try await receiver.run(.vocabulary, replica: second.vocabulary, account: "test-account")
    try await sender.run(.vocabulary, replica: first.vocabulary, account: "test-account")
    #expect(first.vocabulary.vocabularyRules.map(\.id) == [two.id])
    #expect(second.vocabulary.vocabularyRules.map(\.id) == [two.id])
  }

  @Test func acceptedUploadWithLostResponseDoesNotRestoreALaterLocalDeletion() async throws {
    let cloud = TestCloud(), settings = UITestSettingsStore()
    let app = makeHarness(settingsStore: settings).model
    await app.waitForInitialVoiceConfiguration()
    let word = VocabularyRule(pattern: "test-name", replacement: "Test Name")
    #expect(app.vocabulary.saveVocabularyCorrectionRule(word) == .created(ruleID: word.id))
    let sync = ICloudSyncSession(transport: cloud, settings: settings)
    await cloud.loseNextSaveResponse()
    await #expect(throws: ICloudSyncError.self) {
      try await sync.run(.vocabulary, replica: app.vocabulary, account: "test-account")
    }
    app.vocabulary.deleteVocabularyRule(word.id)
    try await sync.run(.vocabulary, replica: app.vocabulary, account: "test-account")
    let remote = try await cloud.changes(in: .vocabulary, account: "test-account", since: nil)
    #expect(remote.changes.count == 2)
    #expect(remote.changes.last?.body == nil)
    #expect(app.vocabulary.vocabularyRules.isEmpty)
  }

  @Test func rimeExchangesOnlyValidatedDictionarySnapshots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func profile(_ id: UUID) throws -> URL {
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
    let firstID = UUID(), source = try profile(firstID), destination = try profile(UUID())
    let first = RimeSyncReplica(profile: source, helper: source)
    let second = RimeSyncReplica(profile: destination, helper: destination)
    let entries = try await first.index()
    #expect(entries.count == 1)
    let key = try #require(entries.keys.first)
    let data = try await first.read(key, matching: try #require(entries[key]))
    _ = try await second.apply(data, id: key, localID: nil)
    let imported = destination.appendingPathComponent("sync/rill-" + firstID.uuidString.lowercased())
    #expect(try FileManager.default.contentsOfDirectory(atPath: imported.path) == ["pinyin_simp.userdb.txt"])
    #expect(try await second.index().count == 1)
    let wrong = source.appendingPathComponent("sync/rill-" + firstID.uuidString.lowercased() + "/pinyin_simp.userdb.txt")
    try Data("#@/db_name\tother_dictionary\n".utf8).write(to: wrong)
    await #expect(throws: ICloudSyncError.self) { try await first.index() }
  }

  @Test func disabledSyncMakesNoAccountRequestAndAccountChangesDisarmIt() async throws {
    let cloud = TestCloud(), settings = UITestSettingsStore()
    let app = makeHarness(settingsStore: settings).model
    await app.waitForInitialVoiceConfiguration()
    let model = ICloudSyncModel(settings: settings, transport: cloud, replicas: [.vocabulary: app.vocabulary])
    model.start()
    while model.isChanging { await Task.yield() }
    #expect(model.enabled.isEmpty)
    #expect(await cloud.accountReads == 0)
    model.set(.vocabulary, enabled: true)
    while model.isChanging || model.isSyncing { await Task.yield() }
    #expect(model.status == .updated)
    await cloud.switchAccount()
    model.syncNow()
    while model.isSyncing { await Task.yield() }
    #expect(model.enabled.isEmpty)
    #expect(model.status == .accountChanged)
    #expect(await cloud.count(.vocabulary) == 0)
    await model.stop()
  }
}
