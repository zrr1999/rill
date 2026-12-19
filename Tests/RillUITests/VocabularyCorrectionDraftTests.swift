import XCTest
@testable import RillCore
@testable import RillUI

final class VocabularyCorrectionDraftTests: XCTestCase {
  func testCollectionCorrectionUsesVisibleTextAndOnlyKnownScope() throws {
    let record = Record(
      payload: .text("open aaa now"),
      provenance: .init(source: .init(kind: .voiceInput), sourceBundleIdentifier: "com.example.editor"))
    let request = try XCTUnwrap(RecordCorrectionRequest(record: record))
    XCTAssertEqual(request.id, record.id)
    var draft = VocabularyCorrectionDraft(source: request.source)
    XCTAssertEqual(draft.originalText, "open aaa now")
    draft.updateCorrectedText("open BBB now")
    XCTAssertNil(draft.proposedRule)
    draft.selectOption(id: .mapping)
    XCTAssertEqual(draft.unknownScopeFields, [.recordCollectionID, .locale])
    XCTAssertNil(draft.proposedRule)
    draft.setAnyScopeConfirmed(true, for: .locale)
    XCTAssertNil(draft.proposedRule)
    draft.setAnyScopeConfirmed(true, for: .recordCollectionID)
    let rule = try XCTUnwrap(draft.proposedRule)
    XCTAssertEqual(rule.pattern, "aaa")
    XCTAssertEqual(rule.replacement, "BBB")
    XCTAssertEqual(rule.scope.bundleIdentifier, "com.example.editor")
    XCTAssertNil(rule.scope.recordCollectionID)
    XCTAssertNil(rule.scope.locale)
    for payload in [RecordPayload.text(" \n "), .image(Data()), .files([])] {
      XCTAssertNil(RecordCorrectionRequest(record: Record(payload: payload, provenance: record.provenance)))
    }
  }

  func testEligibilityRequiresCompletedCorrectionSourceAndVisibleHistoryPreviews() {
    let eligible = historyRecord(outcome: .completed, includesSource: true)
    XCTAssertTrue(
      VocabularyCorrectionDraft.isEligible(
        record: eligible,
        privacyPreviewMode: .restricted
      )
    )
    XCTAssertTrue(
      VocabularyCorrectionDraft.isEligible(record: eligible, privacyPreviewMode: .full)
    )
    XCTAssertFalse(
      VocabularyCorrectionDraft.isEligible(record: eligible, privacyPreviewMode: .disabled)
    )
    XCTAssertFalse(
      VocabularyCorrectionDraft.isEligible(
        record: historyRecord(outcome: .failed, includesSource: true),
        privacyPreviewMode: .restricted
      )
    )
    XCTAssertFalse(
      VocabularyCorrectionDraft.isEligible(
        record: historyRecord(outcome: .completed, includesSource: false),
        privacyPreviewMode: .restricted
      )
    )
  }

  func testRecordInitializerEnforcesEligibility() {
    let eligible = historyRecord(outcome: .completed, includesSource: true)

    XCTAssertNotNil(
      VocabularyCorrectionDraft(record: eligible, privacyPreviewMode: .restricted)
    )
    XCTAssertNil(
      VocabularyCorrectionDraft(record: eligible, privacyPreviewMode: .disabled)
    )
  }

  func testTextEditGeneratesPlannerOptionsButRequiresExplicitSelection() throws {
    let source = correctionSource(
      text: "open aaa now",
      context: VocabularyRuleContext(
        bundleIdentifier: "com.example.editor",
        recordCollectionID: groupID,
        locale: "en-US"
      )
    )
    var draft = VocabularyCorrectionDraft(source: source)

    draft.updateCorrectedText("open BBB now")

    XCTAssertEqual(draft.status, .optionsAvailable)
    XCTAssertEqual(draft.options.map(\.id), [.mapping, .hotword])
    XCTAssertNil(draft.selectedOptionID)
    XCTAssertNil(draft.proposedRule)

    draft.selectOption(id: .mapping)

    let rule = try XCTUnwrap(draft.proposedRule)
    XCTAssertEqual(rule.kind, .mapping)
    XCTAssertEqual(rule.pattern, "aaa")
    XCTAssertEqual(rule.replacement, "BBB")
    XCTAssertEqual(rule.matchMode, .exactPhrase)
    XCTAssertFalse(rule.caseSensitive)
    XCTAssertEqual(rule.scope, source.context.ruleScope)
    XCTAssertEqual(draft.proposedRule?.id, rule.id)
    XCTAssertEqual(draft.proposedRule?.createdAt, rule.createdAt)
  }

  func testCorrectionsRequireExactlyTheMissingScopeConfirmations() {
    let fields = VocabularyCorrectionScopeField.allCases
    for knownMask in 0..<(1 << fields.count) {
      let known = Set(fields.enumerated().compactMap { knownMask & (1 << $0.offset) != 0 ? $0.element : nil })
      let context = VocabularyRuleContext(
        bundleIdentifier: known.contains(.bundleIdentifier) ? "com.example.editor" : nil,
        recordCollectionID: known.contains(.recordCollectionID) ? groupID : nil,
        locale: known.contains(.locale) ? "en" : nil)
      var draft = VocabularyCorrectionDraft(source: correctionSource(text: "launch old name", context: context))
      draft.updateCorrectedText("launch NewName")
      draft.selectOption(id: .mapping)
      let unknown = Set(fields).subtracting(known)
      XCTAssertEqual(draft.unknownScopeFields, unknown)
      for confirmedMask in 0..<(1 << fields.count) {
        let confirmed = Set(fields.enumerated().compactMap { confirmedMask & (1 << $0.offset) != 0 ? $0.element : nil })
        for field in fields { draft.setAnyScopeConfirmed(confirmed.contains(field), for: field) }
        XCTAssertEqual(
          draft.proposedRule?.scope, unknown.isSubset(of: confirmed) ? context.ruleScope : nil,
          "known=\(known), confirmed=\(confirmed)")
      }
    }
  }

  func testKnownScopeIsPreservedAndCannotBeConfirmedAsUnknown() throws {
    let context = VocabularyRuleContext(
      bundleIdentifier: "  com.example.editor  ",
      recordCollectionID: groupID,
      locale: nil
    )
    var draft = VocabularyCorrectionDraft(source: correctionSource(text: "foo", context: context))
    draft.updateCorrectedText("bar")
    draft.selectOption(id: .mapping)

    draft.setAnyScopeConfirmed(true, for: .bundleIdentifier)
    XCTAssertFalse(draft.confirmedAnyScopeFields.contains(.bundleIdentifier))
    XCTAssertNil(draft.proposedRule)

    draft.setAnyScopeConfirmed(true, for: .locale)
    let rule = try XCTUnwrap(draft.proposedRule)
    XCTAssertEqual(rule.scope.bundleIdentifier, "com.example.editor")
    XCTAssertEqual(rule.scope.recordCollectionID, groupID)
    XCTAssertNil(rule.scope.locale)
  }

  func testHotwordRuleIsNormalized() throws {
    var draft = VocabularyCorrectionDraft(source: correctionSource(text: "open project"))
    draft.updateCorrectedText("open Rill project")
    draft.selectOption(id: .hotword)
    confirmEveryUnknownScope(on: &draft)

    let rule = try XCTUnwrap(draft.proposedRule)
    XCTAssertEqual(rule.kind, .hotword)
    XCTAssertEqual(rule.pattern, "Rill")
    XCTAssertEqual(rule.replacement, "")
    XCTAssertEqual(rule.matchMode, .exactPhrase)
    XCTAssertFalse(rule.caseSensitive)
  }

  func testUnchangedInvalidAndOverlongTextProduceNoOptions() {
    let source = correctionSource(text: "original")
    var draft = VocabularyCorrectionDraft(
      source: source,
      planner: VocabularyCorrectionPlanner(maximumTextCharacterCount: 10)
    )

    draft.updateCorrectedText("original")
    XCTAssertEqual(draft.status, .unchanged)
    XCTAssertTrue(draft.options.isEmpty)

    draft.updateCorrectedText("o\u{0000}riginal")
    XCTAssertEqual(draft.status, .invalid(.containsControlCharacters))
    XCTAssertTrue(draft.options.isEmpty)

    draft.updateCorrectedText("an overlong correction")
    XCTAssertEqual(draft.status, .invalid(.textExceedsCharacterLimit(10)))
    XCTAssertTrue(draft.options.isEmpty)
  }

  func testOutOfBoundsSelectionDoesNotProduceRule() {
    var draft = VocabularyCorrectionDraft(source: correctionSource(text: "old"))
    draft.updateCorrectedText("new")
    draft.selectOption(at: 0)
    confirmEveryUnknownScope(on: &draft)
    XCTAssertNotNil(draft.proposedRule)

    draft.selectOption(at: draft.options.count)

    XCTAssertNil(draft.selectedOptionID)
    XCTAssertTrue(draft.confirmedAnyScopeFields.isEmpty)
    XCTAssertNil(draft.proposedRule)
  }

  func testTextAndOptionUpdatesClearSelectionAndScopeConfirmations() {
    var draft = VocabularyCorrectionDraft(source: correctionSource(text: "old term"))
    draft.updateCorrectedText("new term")
    draft.selectOption(id: .mapping)
    confirmEveryUnknownScope(on: &draft)
    XCTAssertNotNil(draft.proposedRule)

    draft.selectOption(id: .hotword)
    XCTAssertEqual(draft.selectedOptionID, .hotword)
    XCTAssertTrue(draft.confirmedAnyScopeFields.isEmpty)
    XCTAssertNil(draft.proposedRule)

    confirmEveryUnknownScope(on: &draft)
    draft.updateCorrectedText("newer term")
    XCTAssertNil(draft.selectedOptionID)
    XCTAssertTrue(draft.confirmedAnyScopeFields.isEmpty)
    XCTAssertNil(draft.proposedRule)
  }

  private let groupID = UUID(uuidString: "00000000-0000-0000-0000-000000000123")!

  private func historyRecord(
    outcome: HistoryOutcome,
    includesSource: Bool
  ) -> WorkflowResultRecord {
    WorkflowResultRecord(
      workflow: WorkflowPresentation(fallbackName: "Dictation"),
      finalText: outcome == .completed ? "Rill" : nil,
      failureMessage: outcome == .failed ? "Failed" : nil,
      outcome: outcome,
      correctionSource: includesSource ? correctionSource(text: "vox type") : nil
    )
  }

  private func correctionSource(
    text: String,
    context: VocabularyRuleContext = .init()
  ) -> RecognitionCorrectionSource {
    RecognitionCorrectionSource(preMappingText: text, context: context)
  }

  private func confirmEveryUnknownScope(on draft: inout VocabularyCorrectionDraft) {
    for field in draft.unknownScopeFields {
      draft.setAnyScopeConfirmed(true, for: field)
    }
  }
}

private extension VocabularyRuleContext {
  var ruleScope: VocabularyRuleScope {
    VocabularyCorrectionScopeAssessment(context: self).knownConstraints
  }
}
