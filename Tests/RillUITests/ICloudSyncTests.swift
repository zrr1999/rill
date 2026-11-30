import Foundation
import RillCore
import RillDomainTestSupport
import Testing
@testable import RillUI

@MainActor
struct ICloudSyncTests {
  @Test func vocabularyMergesIndependentOfflineChangesAndHonorsDeletion() async throws {
    let cloud = TestICloudTransport(), a = UITestSettingsStore(), b = UITestSettingsStore()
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
    let cloud = TestICloudTransport(), settings = UITestSettingsStore()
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

  @Test func disabledSyncMakesNoAccountRequestAndAccountChangesDisarmIt() async throws {
    let cloud = TestICloudTransport(), settings = UITestSettingsStore()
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
