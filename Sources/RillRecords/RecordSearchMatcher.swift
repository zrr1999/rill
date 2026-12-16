import Foundation
import RillCore

struct RecordSearchMatcher: Sendable {
  let keywords: [String]
  let words: [String]
  let canApproximate: Bool

  init(_ query: RecordQuery) {
    let text = SearchText.fold(query.text).trimmingCharacters(in: .whitespacesAndNewlines)
    keywords = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard query.matching == .approximate, text.utf8.count <= 160,
      text.unicodeScalars.allSatisfy(\.isASCII), !text.contains("://"), !text.hasPrefix("/"),
      text.contains(" ") || text.range(of: "[0-9]{3,}", options: .regularExpression) == nil
    else {
      words = []
      canApproximate = false
      return
    }
    words = SearchText.words(text)
    canApproximate = (1...8).contains(words.count)
  }

  func matchesLiteral(_ text: String, metadata: String) -> Bool {
    keywords.allSatisfy { text.contains($0) || metadata.contains($0) }
  }

  func matches(_ content: RecordSearchDocument, metadata: RecordSearchDocument) -> Bool {
    if matchesLiteral(content.text, metadata: metadata.text) { return true }
    guard canApproximate else { return false }
    return words.allSatisfy { word in
      if word.contains(where: \.isNumber) {
        return [content.approximation, metadata.approximation].compactMap { $0 }
          .contains { $0.words.contains(word) }
      }
      if content.text.contains(word) || metadata.text.contains(word) { return true }
      return [content.approximation, metadata.approximation].compactMap { $0 }.contains { text in
        text.words.contains { SearchText.isNear(word, $0) }
          || (3...40).contains(word.count) && text.pinyin.contains { $0.matches(word) }
      }
    }
  }
}

struct RecordSearchDocument: Sendable {
  let text: String
  var approximation: SearchApproximation?

  init(_ text: String) { self.text = SearchText.fold(text) }

  var byteCount: Int { text.utf8.count + (approximation?.byteCount ?? 0) }

  @concurrent
  func preparingApproximation() async throws -> Self {
    guard approximation == nil else { return self }
    var prepared = self
    prepared.approximation = try SearchApproximation(text)
    return prepared
  }
}

/// FIFO by first admission. Preparing pinyin for an existing document updates
/// its weight in place, without searching or rewriting the queue for each hit.
struct RecordSearchCache {
  private let maximumBytes: Int
  private var documents: [RecordID: RecordSearchDocument] = [:]
  private var order: ArraySlice<RecordID> = []
  private var bytes = 0

  init(maximumBytes: Int = 16 * 1_024 * 1_024) {
    self.maximumBytes = maximumBytes
  }

  subscript(_ id: RecordID) -> RecordSearchDocument? { documents[id] }

  mutating func insert(_ content: RecordSearchDocument, for id: RecordID) {
    let cost = content.byteCount
    guard cost <= maximumBytes else { return }
    if let previous = documents.updateValue(content, forKey: id) {
      bytes -= previous.byteCount
    } else {
      order.append(id)
    }
    bytes += cost
    while bytes > maximumBytes, let oldest = order.popFirst() {
      bytes -= documents.removeValue(forKey: oldest)?.byteCount ?? 0
    }
    // Release the unused prefix periodically without shifting every eviction.
    if order.startIndex > max(256, order.count) { order = Array(order)[...] }
  }

  mutating func removeAll(where shouldRemove: (RecordID) -> Bool) {
    order.removeAll { id in
      guard shouldRemove(id) else { return false }
      bytes -= documents.removeValue(forKey: id)?.byteCount ?? 0
      return true
    }
  }
}
