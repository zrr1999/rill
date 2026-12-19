@testable import RillWorkflows
import Foundation
import Testing
@testable import RillCore
@testable import RillRecords

struct RecordSearchTests {
  @Test func fallbackPaginationKeepsMatchingModeAndRejectsChangedCatalogOrQuery() async throws {
    let store = RecordStore()
    for index in 0..<7 { _ = try await store.ingest(draft("剪贴板内容 \(index)"), into: []) }
    let query = RecordQuery(text: "jiantieban")
    let first = try await RecordSearch.page(in: store, query: query, limit: 3)
    let cursor = try #require(first.cursor)
    #expect(cursor.matching == .approximate)
    let second = try await RecordSearch.page(in: store, query: query, after: cursor, limit: 3)
    let third = try await RecordSearch.page(in: store, query: query, after: second.cursor, limit: 3)
    #expect(Set((first.records + second.records + third.records).map(\.id)).count == 7)
    #expect(third.cursor == nil)
    await #expect(throws: RecordStoreError.membershipChanged) {
      try await RecordSearch.page(in: store, query: .init(text: "other"), after: cursor)
    }
    _ = try await store.ingest(draft("new record"), into: [])
    await #expect(throws: RecordStoreError.membershipChanged) {
      try await RecordSearch.page(in: store, query: query, after: cursor)
    }
  }

  @Test func literalWinsEvenWhenItAppearsAfterEmptyScanPages() async throws {
    let store = RecordStore()
    let literal = try await store.ingest(draft("jiantieban literal"), into: [])
    _ = try await store.ingest(draft("剪贴板"), into: [])
    for index in 0..<270 { _ = try await store.ingest(draft("unrelated \(index)"), into: []) }
    let page = try await RecordSearch.page(in: store, query: .init(text: "jiantieban"))
    #expect(page.records.map(\.id) == [literal.id])
    #expect(page.cursor == nil)
  }

  @Test(arguments: ["", "中文", "https://example.org", "/tmp/file", "INV-123", String(repeating: "x", count: 161)])
  func literalOnlyMissScansEachPageOnce(_ text: String) async throws {
    let page = try await RecordSearch.page(query: .init(text: text), limit: 20) { query, offset, _ in
      #expect(query.matching == .literal)
      return .init(revision: 3, records: [], nextOffset: offset == 0 ? 256 : nil)
    }
    #expect(page.revision == 3)
    #expect(page.records.isEmpty)
    #expect(page.cursor == nil)
  }

  @Test func preparingSearchDataKeepsFIFOOrderAndChargesOnlyTheNewWeight() async throws {
    let first = RecordID(), second = RecordID(), third = RecordID()
    let literal = RecordSearchDocument("abcd")
    let prepared = try await literal.preparingApproximation()
    var cache = RecordSearchCache(maximumBytes: literal.byteCount + prepared.byteCount)
    cache.insert(literal, for: first)
    cache.insert(literal, for: second)
    cache.insert(prepared, for: first)
    #expect(cache[first]?.approximation != nil)
    #expect(cache[second]?.text == literal.text)
    cache.insert(literal, for: third)
    #expect(cache[first] == nil)
    #expect(cache[second] != nil)
    #expect(cache[third] != nil)
    cache.removeAll { $0 == second }
    cache.insert(prepared, for: first)
    #expect(cache[first] != nil)
    #expect(cache[second] == nil)
    #expect(cache[third] != nil)
  }

  @Test func evictionSurvivesRepeatedQueueCompactionAndOversizeUpgrades() async throws {
    let literal = RecordSearchDocument("abcd")
    let oversized = try await literal.preparingApproximation()
    var cache = RecordSearchCache(maximumBytes: literal.byteCount)
    var last = RecordID()
    for _ in 0..<600 {
      let id = RecordID()
      cache.insert(literal, for: id)
      cache.insert(oversized, for: id)
      #expect(cache[last] == nil)
      #expect(cache[id]?.text == literal.text)
      #expect(cache[id]?.approximation == nil)
      last = id
    }
  }

  @Test func cancellationBetweenEmptyPagesStopsScanning() async throws {
    let fetch = HeldSearchPage()
    let task = Task {
      try await RecordSearch.page(query: .init(text: "missing"), limit: 20, fetch: fetch.fetch)
    }
    await fetch.waitUntilEntered()
    task.cancel()
    await fetch.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await fetch.calls == 1)
  }

  private func draft(_ text: String) -> RecordDraft {
    .init(payload: .text(text), provenance: .init(source: .init(kind: .systemClipboard)))
  }
}

private actor HeldSearchPage {
  var calls = 0
  private var pending: CheckedContinuation<RecordQueryPage, Never>?
  private var entered: CheckedContinuation<Void, Never>?
  func fetch(_ query: RecordQuery, _ offset: Int, _ limit: Int) async -> RecordQueryPage {
    calls += 1
    return await withCheckedContinuation {
      pending = $0
      entered?.resume()
      entered = nil
    }
  }
  func waitUntilEntered() async {
    if pending != nil { return }
    await withCheckedContinuation { entered = $0 }
  }
  func release() {
    pending?.resume(returning: .init(revision: 1, records: [], nextOffset: 256))
    pending = nil
  }
}
