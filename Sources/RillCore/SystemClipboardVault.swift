import Foundation

/// Only metadata is returned when the vault is opened. Text is fetched one item at a time.
public struct SystemClipboardVaultEntry: Codable, Identifiable, Equatable, Sendable {
  public let id: UUID
  public let capturedAt: Date
  public let applicationName: String?

  public init(capturedAt: Date = Date(), applicationName: String?) {
    self.id = UUID()
    self.capturedAt = capturedAt
    self.applicationName = applicationName
  }
}

public protocol SystemClipboardVaultWriting: Sendable {
  func saveClipboardSecret(_ text: String, entry: SystemClipboardVaultEntry) async throws
}

public protocol SystemClipboardVault: SystemClipboardVaultWriting {
  func clipboardVaultEntries() async throws -> [SystemClipboardVaultEntry]
  func clipboardSecret(id: UUID) async throws -> String
  func deleteClipboardSecret(id: UUID) async throws
}
