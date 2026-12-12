import Security
import XCTest
@testable import RillCore
@testable import RillPlatform

final class KeychainCredentialStoreTests: XCTestCase {
  func testDataProtectionQueryIsLocalAndNonSynchronizable() {
    let store = KeychainCredentialStore(
      service: "dev.zrr.Rill.tests",
      useDataProtectionKeychain: true
    )

    let query = store.baseQuery(for: .openAIAPIKey, useDataProtectionKeychain: true)

    XCTAssertTrue(store.usesDataProtectionKeychain)
    XCTAssertEqual(query[kSecUseDataProtectionKeychain] as? Bool, true)
    XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
    XCTAssertEqual(query[kSecAttrService] as? String, "dev.zrr.Rill.tests")
    XCTAssertEqual(query[kSecAttrAccount] as? String, SecureCredentialKey.openAIAPIKey.rawValue)
  }

  func testOpenAIUsesItsOwnKeychainAccount() {
    let store = KeychainCredentialStore(
      service: "dev.zrr.Rill.tests",
      useDataProtectionKeychain: true
    )

    let query = store.baseQuery(for: .openAIAPIKey, useDataProtectionKeychain: true)

    XCTAssertEqual(
      query[kSecAttrAccount] as? String,
      SecureCredentialKey.openAIAPIKey.rawValue
    )
    XCTAssertNotEqual(
      query[kSecAttrAccount] as? String,
      SecureCredentialKey.legacyWhisperKitModelToken.rawValue
    )
  }

  func testLegacyCleanupExplicitlyTargetsOnlyTheLoginKeychain() {
    let store = KeychainCredentialStore(
      service: "dev.zrr.Rill.tests",
      useDataProtectionKeychain: true
    )

    let query = store.baseQuery(for: .openAIAPIKey, useDataProtectionKeychain: false)

    XCTAssertEqual(query[kSecUseDataProtectionKeychain] as? Bool, false)
    XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
    XCTAssertEqual(query[kSecAttrService] as? String, store.service)
    XCTAssertEqual(query[kSecAttrAccount] as? String, SecureCredentialKey.openAIAPIKey.rawValue)
  }

  func testCredentialSurvivesMigrationRepeatedReadsAndReplacement() async throws {
    let service = "dev.zrr.Rill.tests.\(UUID().uuidString)"
    let legacy = KeychainCredentialStore(service: service, useDataProtectionKeychain: false)
    let store = KeychainCredentialStore(service: service)
    addTeardownBlock { try await store.removeCredential(for: .openAIAPIKey) }

    try await legacy.setCredential("original", for: .openAIAPIKey)
    let first = try await store.credential(for: .openAIAPIKey)
    XCTAssertEqual(first, "original")
    if store.usesDataProtectionKeychain {
      let remaining = try await legacy.credential(for: .openAIAPIKey)
      XCTAssertNil(remaining)
    }
    let second = try await store.credential(for: .openAIAPIKey)
    XCTAssertEqual(second, "original")

    try await store.setCredential("replacement", for: .openAIAPIKey)
    let reopened = KeychainCredentialStore(service: service)
    let saved = try await reopened.credential(for: .openAIAPIKey)
    XCTAssertEqual(saved, "replacement")
    try await reopened.removeCredential(for: .openAIAPIKey)
    let removed = try await store.credential(for: .openAIAPIKey)
    XCTAssertNil(removed)
  }
}
