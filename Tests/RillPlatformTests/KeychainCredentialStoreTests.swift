import Foundation
import XCTest
import RillCore
@testable import RillPlatform

final class KeychainCredentialStoreTests: XCTestCase {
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
