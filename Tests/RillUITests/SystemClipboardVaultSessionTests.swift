import RillCore
import XCTest
@testable import RillUI

actor TestClipboardVault: SystemClipboardVault {
  private var items: [SystemClipboardVaultEntry]
  private(set) var calls: [String] = []
  var beforeRead: (@Sendable () async -> Void)?

  init(_ items: [SystemClipboardVaultEntry]) { self.items = items }
  func saveClipboardSecret(_ text: String, entry: SystemClipboardVaultEntry) { items.insert(entry, at: 0) }
  func clipboardVaultEntries() -> [SystemClipboardVaultEntry] {
    calls.append("list")
    return items
  }
  func clipboardSecret(id: UUID) async -> String {
    calls.append("read")
    await beforeRead?()
    return "synthetic text"
  }
  func deleteClipboardSecret(id: UUID) {
    calls.append("delete")
    items.removeAll { $0.id == id }
  }
  func onRead(_ action: @escaping @Sendable () async -> Void) { beforeRead = action }
}

@MainActor
final class SystemClipboardVaultSessionTests: XCTestCase {
  private var authorized = false

  func testOwnerAuthenticationGatesListingCopyAndDeletion() async {
    let item = SystemClipboardVaultEntry(applicationName: "Editor")
    let store = TestClipboardVault([item])
    var copies: [String] = []
    let session = SystemClipboardVaultSession(
      store: store, authenticate: { _ in self.authorized },
      copyText: {
        copies.append($0)
        return true
      })
    await session.unlock(reason: "Test")
    await session.copy(item.id)
    await session.delete(item.id)
    let denied = await store.calls
    XCTAssertEqual(denied, [])
    XCTAssertTrue(copies.isEmpty)
    XCTAssertEqual(session.error, .vaultLocked)

    authorized = true
    await session.unlock(reason: "Test")
    XCTAssertEqual(session.entries, [item])
    await session.copy(UUID())
    await session.copy(item.id)
    XCTAssertEqual(copies, ["synthetic text"])
    XCTAssertEqual(session.copiedID, item.id)
    await session.delete(item.id)
    XCTAssertTrue(session.entries.isEmpty)
    await session.copy(item.id)
    let completed = await store.calls
    XCTAssertEqual(completed, ["list", "read", "delete"])
  }

  func testClosingWhileReadingCancelsCopyAndPreventsReopeningTheSession() async {
    let item = SystemClipboardVaultEntry(applicationName: nil)
    let store = TestClipboardVault([item])
    let session = SystemClipboardVaultSession(
      store: store, authenticate: { _ in true },
      copyText: { _ in
        XCTFail("Late copy")
        return false
      })
    await session.unlock(reason: "Test")
    await store.onRead { [weak session] in await session?.end() }
    await session.copy(item.id)
    await session.unlock(reason: "Test")
    XCTAssertTrue(session.entries.isEmpty)
    XCTAssertNil(session.expiresAt)
    let calls = await store.calls
    XCTAssertEqual(calls, ["list", "read"])
  }
}
