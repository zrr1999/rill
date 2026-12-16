import Testing
@testable import RillCore
@testable import RillUI

@MainActor
struct JevPolishingSettingsTests {
  @Test func switchingToClef2RetainsTheAccountButRequiresNewAuthorization() throws {
    let fixture = JevPanelFixture()
    let model = JevAPISettingsModel(service: fixture.service)
    let source = fixture.service.settings
    let account = String(repeating: "a", count: 32)
    model.selectModel(.clef)
    model.setAccountID(account)
    model.setKey("previous-test-key")
    model.isPolishingEnabled = true
    let previous = try #require(source.currentAuthorization())

    model.selectModel(.clef2)
    #expect(model.configuration.accountID == account)
    #expect(!model.isConfigured && !model.isPolishingEnabled)
    #expect(!source.isCurrent(previous))
    #expect(source.rankingAuthorization() == nil)
    model.setKey("new-test-key")
    #expect(source.rankingAuthorization()?.configuration.model == .clef2)
    #expect(source.currentAuthorization() == nil)
  }

  @Test func oneCredentialHasIndependentPolishingConsentAndSynchronousRevocation() throws {
    let fixture = JevPanelFixture()
    let model = JevAPISettingsModel(service: fixture.service)
    let source = fixture.service.settings
    model.setKey(" unit-test-key ")
    #expect(model.isConfigured)
    #expect(!model.isPolishingEnabled)
    #expect(source.currentAuthorization() == nil)
    let ranking = try #require(source.rankingAuthorization())
    model.isPolishingEnabled = true
    let polishing = try #require(source.currentAuthorization())
    #expect(polishing.apiKey == ranking.apiKey)
    model.setKey("bad")
    #expect(model.error == .invalidInput)
    #expect(source.isCurrent(ranking) && source.isCurrent(polishing))
    model.setKey("replacement-test-key")
    #expect(!source.isCurrent(ranking) && !source.isCurrent(polishing))
    #expect(model.isPolishingEnabled)
    let replacement = try #require(source.rankingAuthorization())
    model.isPolishingEnabled = false
    #expect(source.isCurrent(replacement))
    #expect(source.currentAuthorization() == nil)
    model.isPolishingEnabled = true
    model.setKey("")
    #expect(!model.isConfigured && !model.isPolishingEnabled)
    #expect(!source.isCurrent(replacement))
    model.setKey("another-valid-key")
    #expect(!model.isPolishingEnabled)
    let fresh = DecisionModelSettingsSource()
    #expect(!fresh.isConfigured && !fresh.isPolishingEnabled)
  }
}
