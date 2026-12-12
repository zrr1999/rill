import Foundation
import RillCore

extension SQLitePersistenceSession {
  // Reuse the local encrypted key/value store without exposing vault rows as AppSettingKeys.
  // The index and each body are authenticated separately, bound to their own storage keys.
  private static let vaultIndex = "clipboard.vault.index"
  private static func vaultKey(_ id: UUID) -> String { "clipboard.vault.item.\(id.uuidString)" }

  func clipboardVaultEntries() throws -> [SystemClipboardVaultEntry] {
    guard let index = try protectedValue(forKey: Self.vaultIndex) else { return [] }
    return try JSONDecoder().decode([SystemClipboardVaultEntry].self, from: Data(index.utf8))
  }

  func saveClipboardSecret(_ text: String, entry: SystemClipboardVaultEntry) throws {
    try withImmediateTransaction {
      var entries = try clipboardVaultEntries()
      entries.removeAll { $0.id == entry.id }
      entries.insert(entry, at: 0)
      try upsertProtectedValue(text, forKey: Self.vaultKey(entry.id))
      while entries.count > 50 {
        try removeVaultText(entries.removeLast().id)
      }
      try saveVaultIndex(entries)
    }
  }

  func clipboardSecret(id: UUID) throws -> String {
    guard let text = try protectedValue(forKey: Self.vaultKey(id)) else {
      throw SQLitePersistenceError.decodingRow("Missing clipboard vault entry.")
    }
    return text
  }

  func deleteClipboardSecret(id: UUID) throws {
    try withImmediateTransaction {
      let remaining = try clipboardVaultEntries().filter { $0.id != id }
      try removeVaultText(id)
      try saveVaultIndex(remaining)
    }
  }

  private func removeVaultText(_ id: UUID) throws {
    try database.execute(sql: "DELETE FROM app_settings WHERE key = ?;", arguments: [Self.vaultKey(id)])
  }

  private func saveVaultIndex(_ entries: [SystemClipboardVaultEntry]) throws {
    let data = try JSONEncoder().encode(entries)
    try upsertProtectedValue(String(decoding: data, as: UTF8.self), forKey: Self.vaultIndex)
  }
}
