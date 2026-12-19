import Foundation
import Observation
import RillCore

/// A single presentation of the vault. Its observable state never holds clipboard text.
@MainActor @Observable
public final class SystemClipboardVaultSession {
  private let store: any SystemClipboardVault
  private let authenticate: (String) async throws -> Bool
  private let copyText: (String) -> Bool
  private var ended = false
  private(set) var expiresAt: ContinuousClock.Instant?
  private(set) var entries: [SystemClipboardVaultEntry] = []
  private(set) var copiedID: UUID?
  private(set) var isBusy = false
  private(set) var error: PrivacySettingsTextKey?

  public init(
    store: any SystemClipboardVault,
    authenticate: @escaping @MainActor (String) async throws -> Bool,
    copyText: @escaping @MainActor (String) -> Bool
  ) {
    self.store = store
    self.authenticate = authenticate
    self.copyText = copyText
  }

  func unlock(reason: String) async {
    guard !ended, !isBusy, expiresAt == nil else { return }
    isBusy = true
    defer { isBusy = false }
    error = nil
    let authorized = try? await authenticate(reason)
    guard !ended, !Task.isCancelled else { return }
    guard authorized == true else {
      error = .vaultLocked
      return
    }
    expiresAt = .now + .seconds(60)
    do {
      let items = try await store.clipboardVaultEntries()
      guard isUnlocked else { return }
      entries = items
    } catch {
      expiresAt = nil
      self.error = .vaultFailed
    }
  }

  func copy(_ id: UUID) async {
    guard beginAction(id) else { return }
    defer { isBusy = false }
    do {
      let text = try await store.clipboardSecret(id: id)
      guard isUnlocked else { return }
      if copyText(text) { copiedID = id } else { error = .vaultFailed }
    } catch {
      self.error = .vaultFailed
    }
  }

  func delete(_ id: UUID) async {
    guard beginAction(id) else { return }
    defer { isBusy = false }
    do {
      try await store.deleteClipboardSecret(id: id)
      entries.removeAll { $0.id == id }
    } catch {
      self.error = .vaultFailed
    }
  }

  func end() {
    ended = true
    entries = []
    expiresAt = nil
    copiedID = nil
  }

  private var isUnlocked: Bool {
    !ended && !Task.isCancelled && expiresAt.map { $0 > .now } == true
  }

  private func beginAction(_ id: UUID) -> Bool {
    guard isUnlocked, !isBusy, entries.contains(where: { $0.id == id }) else { return false }
    copiedID = nil
    error = nil
    isBusy = true
    return true
  }
}
