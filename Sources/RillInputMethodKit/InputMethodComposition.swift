import Foundation

/// Tracks the marked range owned by this input session, never the client's unrelated selection.
@MainActor
final class InputMethodComposition {
  private(set) var hasMarkedText = false
  private var revision: UInt = 0

  func reset() {
    revision &+= 1
    hasMarkedText = false
  }

  // IMK can synchronously reenter during either client call. Publish the change
  // first and let only the latest update continue to the candidate window.
  @discardableResult
  func update(
    commit: String?, preedit: String, caret: Int,
    insert: (String) -> Void,
    mark: (String, NSRange) -> Void
  ) -> Bool {
    revision &+= 1
    let current = revision
    if let commit, !commit.isEmpty {
      hasMarkedText = false
      insert(commit)
      guard revision == current else { return false }
    }
    let shouldMark = !preedit.isEmpty || hasMarkedText
    hasMarkedText = !preedit.isEmpty
    if shouldMark {
      mark(preedit, NSRange(location: min(max(0, caret), preedit.utf16.count), length: 0))
    }
    return revision == current
  }
}
