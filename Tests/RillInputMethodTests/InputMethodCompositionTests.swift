import AppKit
import Testing

@testable import RillInputMethodKit

@MainActor
struct InputMethodCompositionTests {
  @Test(arguments: ["", "keep", "选中文字", "e\u{301}👋🏽"])
  func unhandledEventsPreserveSelectedDocumentText(selection: String) {
    for prefix in ["", "before ", "👩‍💻"] {
      let text = NSTextView()
      let original = prefix + selection + " after"
      let range = NSRange(location: prefix.utf16.count, length: selection.utf16.count)
      text.string = original
      text.setSelectedRange(range)
      let composition = InputMethodComposition()
      apply(composition, to: text, commit: nil, preedit: "")
      #expect(text.string == original)
      #expect(text.selectedRange() == range)
    }
  }

  @Test func compositionReplacesItsOwnMarkedTextAndCommitsOnce() {
    let text = NSTextView()
    text.string = "before after"
    text.setSelectedRange(NSRange(location: 7, length: 0))
    let composition = InputMethodComposition()
    apply(composition, to: text, commit: nil, preedit: "ni")
    apply(composition, to: text, commit: nil, preedit: "nihao")
    apply(composition, to: text, commit: "你好", preedit: "")
    apply(composition, to: text, commit: nil, preedit: "")
    #expect(text.string == "before 你好after")
    #expect(!text.hasMarkedText())
  }

  @Test func cancellationOnlyRemovesTheMarkedComposition() {
    let text = NSTextView()
    text.string = "retained"
    text.setSelectedRange(NSRange(location: 8, length: 0))
    let composition = InputMethodComposition()
    apply(composition, to: text, commit: nil, preedit: "hello")
    apply(composition, to: text, commit: nil, preedit: "")
    #expect(text.string == "retained")
  }

  @Test func commitDuringInsertionDoesNotClearTheClientsSelection() {
    let composition = InputMethodComposition()
    let text = NSTextView()
    apply(composition, to: text, commit: nil, preedit: "ni")
    let current = composition.update(
      commit: "你", preedit: "", caret: 0,
      insert: { value in
        text.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
        text.selectAll(nil)
        apply(composition, to: text, commit: nil, preedit: "")
      },
      mark: { _, _ in Issue.record("A commit already replaced the marked text") })
    #expect(!current)
    #expect(text.string == "你")
    #expect(text.selectedRange() == NSRange(location: 0, length: 1))
    #expect(!composition.hasMarkedText)
  }

  @Test func reentrantMarkWinsOverAnOlderPreeditAndSessionResetInvalidatesCandidates() {
    let composition = InputMethodComposition()
    let text = NSTextView()
    let current = composition.update(
      commit: "你", preedit: "stale", caret: 5,
      insert: { _ in apply(composition, to: text, commit: nil, preedit: "hao") },
      mark: { _, _ in Issue.record("The nested composition owns the preedit") })
    #expect(!current)
    #expect(text.string == "hao")
    #expect(composition.hasMarkedText)
    let afterReset = composition.update(
      commit: nil, preedit: "hao", caret: 3, insert: { _ in },
      mark: { _, _ in composition.reset() })
    #expect(!afterReset)
    #expect(!composition.hasMarkedText)
  }

  private func apply(
    _ composition: InputMethodComposition, to client: NSTextView,
    commit: String?, preedit: String
  ) {
    composition.update(
      commit: commit, preedit: preedit, caret: preedit.utf16.count,
      insert: { client.insertText($0, replacementRange: NSRange(location: NSNotFound, length: 0)) },
      mark: {
        client.setMarkedText(
          $0, selectedRange: $1, replacementRange: NSRange(location: NSNotFound, length: 0))
      })
  }
}
