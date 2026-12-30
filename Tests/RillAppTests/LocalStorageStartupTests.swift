import Combine
import Foundation
import RillCore
import RillPersistence
import RillPlatform
import RillUI
import Security
import Testing

@testable import RillApp

@MainActor
struct LocalStorageStartupTests {
  @Test func normalLaunchNeverSubscribes() {
    let startup = LocalStorageStartup<Int>()
    startup.start(retryEvents: {
      Issue.record("A ready app should not keep polling Keychain")
      return Empty().eraseToAnyPublisher()
    }) { 1 }
    #expect(startup.value == 1)
  }

  @Test func earlyAndRepeatedUnlockHintsBuildOnlyOneRuntime() {
    let startup = LocalStorageStartup<Int>()
    let hints = PassthroughSubject<Void, Never>()
    var cancelled = false
    let events = hints.handleEvents(receiveCancel: { cancelled = true }).eraseToAnyPublisher()
    var attempts = 0
    startup.start(retryEvents: { events }) {
      attempts += 1
      guard attempts >= 3 else { return nil }
      return attempts
    }
    #expect(startup.value == nil)
    hints.send()
    #expect(startup.value == nil)
    hints.send()
    #expect(cancelled)
    hints.send()
    #expect(startup.value == 3)
    #expect(attempts == 3)
  }

  @Test func deferredLaunchLoadsExistingSettingsAndSavesNewChanges() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("rill.sqlite")
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x42, count: AESGCMDataProtector.keyByteCount))
    let store = try SQLitePersistenceStore(databaseURL: url, localDataProtector: protector)
    try await store.setString("simplifiedChinese", forKey: .interfaceLanguage)

    let startup = LocalStorageStartup<AppContainer>()
    let hints = PassthroughSubject<Void, Never>()
    var firstAttempt = true
    startup.start(retryEvents: { hints.eraseToAnyPublisher() }) {
      if firstAttempt {
        firstAttempt = false
        return nil
      }
      return LaunchSmoke.isolatedContainer(store: store, directory: directory)
    }
    #expect(startup.value == nil)
    hints.send()
    let container = try #require(startup.value)
    await container.model.waitForInitialVoiceConfiguration()
    #expect(container.model.settings.language == .simplifiedChinese)
    #expect(container.model.setInterfaceLanguage(.english))
    await container.shutdown()
    let reopened = try SQLitePersistenceStore(databaseURL: url, localDataProtector: protector)
    #expect(try await reopened.string(forKey: .interfaceLanguage) == "english")
  }

  @Test func quitStopsListeningForUnlock() {
    let startup = LocalStorageStartup<Int>()
    let hints = PassthroughSubject<Void, Never>()
    var attempts = 0
    startup.start(retryEvents: { hints.eraseToAnyPublisher() }) {
      attempts += 1
      return attempts == 1 ? nil : 2
    }
    startup.stopRetrying()
    hints.send()
    #expect(startup.value == nil)
    #expect(attempts == 1)
  }

  @Test func transientKeychainErrorsNeverCreateVolatileStores() {
    for status in [errSecInteractionNotAllowed, errSecNotAvailable] {
      let result = AppPersistence.makeBackends { _ in
        throw KeychainLocalDataKeyStore.StoreError.temporarilyUnavailable(status: status)
      }
      #expect(result == nil)
    }
  }

  @Test func invalidKeyRetainsTheExistingFailurePath() {
    let result = AppPersistence.makeBackends { _ in
      throw KeychainLocalDataKeyStore.StoreError.invalidStoredDataType
    }
    #expect(result?.localPersistenceStatus == .sessionOnly(reason: .persistentStorageUnavailable))
    #expect(result?.settingsStore == nil)
  }
}
