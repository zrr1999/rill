import RillCore
import Security
import Testing

@testable import RillPlatform

struct KeychainCredentialQueryTests {
  @Test(arguments: [false, true])
  func modelCredentialQueriesExplicitlySelectOneKeychain(useDataProtection: Bool) {
    let store = KeychainCredentialStore(service: "dev.zrr.Rill.tests", useDataProtectionKeychain: true)
    let query = store.baseQuery(for: .openAIAPIKey, useDataProtectionKeychain: useDataProtection)

    #expect(store.usesDataProtectionKeychain)
    #expect(query[kSecUseDataProtectionKeychain] as? Bool == useDataProtection)
    #expect(query[kSecAttrSynchronizable] as? Bool == false)
    #expect(query[kSecAttrService] as? String == store.service)
    #expect(query[kSecAttrAccount] as? String == SecureCredentialKey.openAIAPIKey.rawValue)
    #expect(query[kSecAttrAccount] as? String != SecureCredentialKey.legacyWhisperKitModelToken.rawValue)
  }

  @Test func unentitledStoresKeepUsingTheLoginKeychain() {
    let store = KeychainCredentialStore(service: "dev.zrr.Rill.tests", useDataProtectionKeychain: false)
    let query = store.baseQuery(for: .legacyWhisperKitModelToken, useDataProtectionKeychain: false)

    #expect(!store.usesDataProtectionKeychain)
    #expect(query[kSecUseDataProtectionKeychain] as? Bool == false)
    #expect(query[kSecAttrSynchronizable] as? Bool == false)
  }
}
