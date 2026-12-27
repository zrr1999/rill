import RillDomainTestSupport
import Foundation
import XCTest

@testable import RillCore
@testable import RillUI

@MainActor
final class GlobalSearchIndexTests: XCTestCase {
  func testNavigationReflectsChangedWorkflowAndLanguageDuringSearch() {
    let search = GlobalSearchModel()
    var workflow = makeWorkflow(name: "Before")
    let first = search.navigationResults(language: .english, workflows: [workflow])
    XCTAssertTrue(first.contains { $0.title == "Before" })
    search.query = "After"
    workflow.name = "After"
    let renamed = search.navigationResults(language: .english, workflows: [workflow])
    XCTAssertFalse(renamed.contains { $0.title == "Before" })
    XCTAssertTrue(renamed.contains { $0.title == "After" })
    let translated = search.navigationResults(language: .simplifiedChinese, workflows: [workflow])
    XCTAssertNotEqual(translated.map(\.title), renamed.map(\.title))
    XCTAssertFalse(search.navigationResults(language: .simplifiedChinese, workflows: []).contains { $0.title == "After" })
  }

  func testSettingsSectionsFollowProgressiveImportanceOrder() {
    XCTAssertEqual(
      SettingsSection.allCases,
      [
        .permissions,
        .speech,
        .decision,
        .llm,
        .tts,
        .input,
        .voiceAssistant,
        .recordPanel,
        .inputMethod,
        .vocabulary,
        .language,
        .privacy,
        .storage,
        .contextMemory,
        .diagnostics,
      ]
    )
  }

  func testSpeechServiceUsesLocalizedLabelsAndKeepsASRSearchTerms() {
    XCTAssertEqual(
      SettingsSection.speech.title(language: .english),
      "Speech Recognition"
    )
    XCTAssertEqual(
      SettingsSection.speech.title(language: .simplifiedChinese),
      "语音识别"
    )
    XCTAssertFalse(SettingsSection.speech.searchKeywords.contains("tts"))
    XCTAssertTrue(SettingsSection.tts.searchKeywords.contains("tts"))
    XCTAssertFalse(SettingsSection.voiceAssistant.searchKeywords.contains("tts"))
  }

  func testDecisionModelsAreDiscoverableAndRouteToTheirSettingsPaneInEveryLanguage() {
    for language in AppLanguage.allCases {
      let results = GlobalSearchIndex.makeResults(
        language: language, workflows: [], historyRecords: [], receipts: [], historyPreviewMode: .full)
      for query in ["jev", "TypeSafe", "  JEV  ", "Clef 2", "clef-2", "Cloudflare Clef Flash"] {
        let destinations = GlobalSearchIndex.filter(results, query: query).map(\.destination)
        XCTAssertTrue(destinations.contains(.settings(.decision)), "\(language) \(query)")
        for item in SettingsItem.allCases {
          XCTAssertTrue(destinations.contains(.settingItem(item)), "\(language) \(query) \(item)")
          let request = SettingsNavigationRequest(section: .speech, item: item)
          XCTAssertEqual(request.section, .decision)
          XCTAssertEqual(request.item, item)
        }
      }
    }
  }

  func testHistoryRetryCopyIsFixedInBothLanguages() {
    XCTAssertEqual(GlobalSearchText.historyRetry(language: .english), "Retry")
    XCTAssertEqual(GlobalSearchText.historyRetry(language: .simplifiedChinese), "重试")
  }

  func testHistoryRetryOnlyAdvancesFailedVisibleNonemptyRequest() {
    XCTAssertEqual(
      GlobalHistorySearchRequestPolicy.nextRetryGeneration(
        currentGeneration: 4,
        isPresented: true,
        query: "  failed query  ",
        state: .failed
      ),
      5
    )
    XCTAssertNil(
      GlobalHistorySearchRequestPolicy.nextRetryGeneration(
        currentGeneration: 4,
        isPresented: false,
        query: "failed query",
        state: .failed
      )
    )

    XCTAssertEqual(
      GlobalHistorySearchRequestPolicy.retryTransition(
        currentGeneration: 4,
        currentFocusRequest: 9,
        isPresented: true,
        query: "failed query",
        state: .failed
      ),
      GlobalHistorySearchRequestPolicy.RetryTransition(
        retryGeneration: 5,
        focusRequest: 10
      ),
      "An accepted Retry must rehome focus before its transient button disappears."
    )
    XCTAssertNil(
      GlobalHistorySearchRequestPolicy.nextRetryGeneration(
        currentGeneration: 4,
        isPresented: true,
        query: " \n ",
        state: .failed
      )
    )
    XCTAssertNil(
      GlobalHistorySearchRequestPolicy.nextRetryGeneration(
        currentGeneration: 4,
        isPresented: true,
        query: "new query",
        state: .searching
      )
    )
  }

  func testHistorySearchRespectsFullRestrictedAndDisabledPreviewModes() throws {
    let workflow = makeWorkflow(name: "Private Dictation")
    let visiblePrefix = "VISIBLE-PREFIX-"
    let tailCanary = "PRIVATE-TAIL-CANARY"
    let body =
      visiblePrefix
      + String(repeating: "x", count: HistoryPreviewPresentation.restrictedCharacterLimit)
      + tailCanary
    let record = WorkflowResultRecord(
      runID: UUID(),
      workflowID: workflow.id,
      workflow: workflow.presentation,
      finalText: body,
      timestamp: Date(timeIntervalSince1970: 100),
      outcome: .completed,
      trigger: .manual
    )

    let full = makeResults(
      workflow: workflow,
      record: record,
      previewMode: .full
    )
    XCTAssertEqual(historyMatches(full, query: tailCanary).count, 1)

    let restricted = makeResults(
      workflow: workflow,
      record: record,
      previewMode: .restricted
    )
    XCTAssertEqual(historyMatches(restricted, query: visiblePrefix).count, 1)
    XCTAssertTrue(historyMatches(restricted, query: tailCanary).isEmpty)
    let restrictedHistory = try XCTUnwrap(
      restricted.first { $0.category == .history }
    )
    XCTAssertFalse(restrictedHistory.searchableText.contains(tailCanary))
    XCTAssertFalse(restrictedHistory.preview?.contains(tailCanary) ?? false)

    let disabled = makeResults(
      workflow: workflow,
      record: record,
      previewMode: .disabled
    )
    XCTAssertTrue(historyMatches(disabled, query: visiblePrefix).isEmpty)
    XCTAssertTrue(historyMatches(disabled, query: tailCanary).isEmpty)
    let disabledHistory = try XCTUnwrap(
      disabled.first { $0.category == .history }
    )
    XCTAssertNil(disabledHistory.preview)
    XCTAssertFalse(disabledHistory.searchableText.contains(visiblePrefix))
    XCTAssertFalse(disabledHistory.searchableText.contains(tailCanary))
  }

  func testSearchUsesAllTermsAndKeepsStableCategoryOrdering() {
    let workflow = makeWorkflow(name: "Cloud Notes")
    let results = GlobalSearchIndex.makeResults(
      language: .english,
      workflows: [workflow],
      historyRecords: [],
      receipts: [],
      historyPreviewMode: .full
    )

    let speechSettings = GlobalSearchIndex.filter(results, query: "openai key")
    XCTAssertEqual(speechSettings.map(\.destination), [.settings(.llm)])
    XCTAssertEqual(GlobalSearchIndex.filter(results, query: "DeepSeek").map(\.destination), [.settings(.llm)])
    for query in ["Jev", "TypeSafe"] {
      XCTAssertEqual(
        GlobalSearchIndex.filter(results, query: query).map(\.destination),
        [.settings(.decision), .settingItem(.jevCredential), .settingItem(.jevPolishing)])
    }
    XCTAssertEqual(
      Set(GlobalSearchIndex.filter(results, query: "API 密钥").map(\.destination)),
      Set([.settingItem(.jevCredential), .settings(.decision), .settings(.llm)]))
    XCTAssertTrue(
      GlobalSearchIndex.filter(results, query: "sensevoice").isEmpty,
      "Preview-only model names must not leak into the public search index."
    )

    let quickDestinations = GlobalSearchIndex.filter(results, query: "")
    XCTAssertFalse(quickDestinations.isEmpty)
    XCTAssertTrue(
      quickDestinations.allSatisfy {
        $0.category == .pages || $0.category == .settings
      }
    )
    XCTAssertEqual(
      quickDestinations.map(\.category.rawValue),
      quickDestinations.map(\.category.rawValue).sorted()
    )
  }

  func testStaticIndexRemainsUsefulWithoutHistoryStorage() {
    let workflow = makeWorkflow(name: "Offline Notes")
    let results = GlobalSearchIndex.filter(
      GlobalSearchIndex.makeStaticResults(
        language: .english,
        workflows: [workflow]
      ),
      query: "Offline Notes"
    )

    XCTAssertEqual(results.map(\.destination), [.workflow(workflow.id)])
    XCTAssertFalse(results.contains { $0.category == .history })
  }

  func testPlannedWorkflowsStayOutOfProductSearch() {
    let active = makeWorkflow(name: "Ready Workflow")
    var planned = makeWorkflow(name: "Future Workflow")
    planned.properties.availability = .planned

    let results = GlobalSearchIndex.makeStaticResults(
      language: .english,
      workflows: [planned, active]
    )

    XCTAssertEqual(
      GlobalSearchIndex.filter(results, query: "Ready Workflow").map(\.destination),
      [.workflow(active.id)]
    )
    XCTAssertTrue(
      GlobalSearchIndex.filter(results, query: "Future Workflow").isEmpty
    )
  }

  func testKeyboardSelectionIsVisibleStableAndClampedToResults() throws {
    let results = GlobalSearchIndex.filter(
      GlobalSearchIndex.makeResults(
        language: .english,
        workflows: [],
        historyRecords: [],
        receipts: [],
        historyPreviewMode: .full
      ),
      query: ""
    )
    XCTAssertGreaterThan(results.count, 2)

    let firstID = try XCTUnwrap(results.first?.id)
    let secondID = results[1].id
    let lastID = try XCTUnwrap(results.last?.id)
    XCTAssertEqual(
      GlobalSearchSelection.reconcile(currentID: nil, results: results),
      firstID
    )
    XCTAssertEqual(
      GlobalSearchSelection.move(currentID: firstID, offset: 1, results: results),
      secondID
    )
    XCTAssertEqual(
      GlobalSearchSelection.move(currentID: firstID, offset: -1, results: results),
      firstID
    )
    XCTAssertEqual(
      GlobalSearchSelection.move(currentID: lastID, offset: 1, results: results),
      lastID
    )
    XCTAssertEqual(
      GlobalSearchSelection.reconcile(currentID: "stale", results: results),
      firstID
    )
    XCTAssertNil(
      GlobalSearchSelection.reconcile(currentID: firstID, results: [])
    )
  }

  private func makeResults(
    workflow: WorkflowDefinition,
    record: WorkflowResultRecord,
    previewMode: PrivacyHistoryPreviewMode
  ) -> [GlobalSearchResult] {
    GlobalSearchIndex.makeResults(
      language: .english,
      workflows: [workflow],
      historyRecords: [record],
      receipts: [],
      historyPreviewMode: previewMode
    )
  }

  private func historyMatches(
    _ results: [GlobalSearchResult],
    query: String
  ) -> [GlobalSearchResult] {
    GlobalSearchIndex.filter(results, query: query).filter { $0.category == .history }
  }

  private func makeWorkflow(name: String) -> WorkflowDefinition {
    WorkflowDefinition(
      name: name,
      trigger: .manual,
      plan: makeTestAudioPlan(recognizerID: "sherpa-onnx.local"),
      ui: WorkflowUIConfig(symbolName: "waveform", accentColorName: "blue")
    )
  }

}

@MainActor
extension AppModelTests {
  func testTypedGlobalSearchDestinationsCreateFreshSupersedableRouteRequests() async throws {
    let workflow = makeDefaultWorkflow()
    let harness = makeHarness(workflow: workflow)
    await waitForEventProcessing(harness)

    harness.model.showSettings(.speech)
    let firstSettingsRequest = try XCTUnwrap(harness.model.settingsNavigationRequest)
    XCTAssertEqual(harness.model.selectedSidebarSection, .records)
    XCTAssertEqual(firstSettingsRequest.section, .speech)

    harness.model.showSettings(.privacy)
    let secondSettingsRequest = try XCTUnwrap(harness.model.settingsNavigationRequest)
    XCTAssertEqual(secondSettingsRequest.section, .privacy)
    XCTAssertNotEqual(firstSettingsRequest.id, secondSettingsRequest.id)

    let historyEntryID = UUID()
    harness.model.showHistoryEntry(historyEntryID)
    XCTAssertEqual(harness.model.selectedSidebarSection, .stream)
    XCTAssertEqual(harness.model.history.runHistoryScope, .recentRuns)
    XCTAssertEqual(harness.model.history.historyNavigationRequest?.entryID, historyEntryID)

    harness.model.openWorkflowEditor(workflowID: workflow.id)
    let firstWorkflowRequest = try XCTUnwrap(harness.model.workflowEditorNavigationRequest)
    XCTAssertEqual(harness.model.selectedSidebarSection, .workflows)
    XCTAssertEqual(firstWorkflowRequest.workflowID, workflow.id)

    harness.model.openWorkflowEditor(workflowID: workflow.id)
    let secondWorkflowRequest = try XCTUnwrap(harness.model.workflowEditorNavigationRequest)
    XCTAssertEqual(secondWorkflowRequest.workflowID, workflow.id)
    XCTAssertNotEqual(firstWorkflowRequest.id, secondWorkflowRequest.id)

    harness.model.openWorkflowEditor(workflowID: UUID())
    XCTAssertEqual(
      harness.model.workflowEditorNavigationRequest?.id,
      secondWorkflowRequest.id,
      "An unknown workflow must not supersede the current editor route."
    )

    harness.model.openWorkflowEditor()
    XCTAssertEqual(harness.model.selectedSidebarSection, .workflows)
    XCTAssertNil(harness.model.workflowEditorNavigationRequest)
  }

  func testContentRoutesDropPendingSettingsNavigationButSettingsKeepsContentNavigation() async throws {
    let harness = makeHarness(workflow: makeDefaultWorkflow())
    await waitForEventProcessing(harness)

    harness.model.showSettings(.speech)
    XCTAssertNotNil(harness.model.settingsNavigationRequest)
    harness.model.selectSidebarSection(.stream)
    XCTAssertFalse(harness.model.isShowingSettings)
    XCTAssertNil(harness.model.settingsNavigationRequest)

    harness.model.showHistoryEntry(UUID())
    XCTAssertNotNil(harness.model.history.historyNavigationRequest)
    harness.model.showSettings(.privacy)
    XCTAssertNotNil(harness.model.history.historyNavigationRequest)
    XCTAssertEqual(harness.model.settingsNavigationRequest?.section, .privacy)

    harness.model.showHistoryEntry(UUID())
    XCTAssertFalse(harness.model.isShowingSettings)
    XCTAssertNil(harness.model.settingsNavigationRequest)
    XCTAssertNotNil(harness.model.history.historyNavigationRequest)
    harness.model.selectSidebarSection(.records)
    XCTAssertNil(harness.model.history.historyNavigationRequest)
  }
}
