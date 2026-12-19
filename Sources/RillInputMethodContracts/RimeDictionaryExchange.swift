import Darwin
import Foundation

public struct RimeDictionaryExchange: Sendable {
  public static let notification = Notification.Name("dev.zrr.Rill.refreshUserDictionaries")
  public let profile: URL
  public var directory: URL { profile.appendingPathComponent("sync", isDirectory: true) }
  private var request: URL { directory.appendingPathComponent(".rill-refresh-request") }
  public var hasRequest: Bool { FileManager.default.fileExists(atPath: request.path) }
  public init(profile: URL) { self.profile = profile }

  public func installation() throws -> UUID {
    let file = profile.appendingPathComponent("installation.yaml")
    let configuration = try String(contentsOf: file, encoding: .utf8)
    func scalar(_ key: String) -> String? {
      guard let line = configuration.components(separatedBy: .newlines).first(where: { $0.hasPrefix(key + ":") }) else { return nil }
      let raw = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
      if raw.first == "'", raw.last == "'" { return String(raw.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
      if raw.first == "\"", raw.last == "\"" { return try? JSONDecoder().decode(String.self, from: Data(raw.utf8)) }
      return raw
    }
    guard let id = scalar("installation_id"), id.hasPrefix("rill-"),
      let uuid = UUID(uuidString: String(id.dropFirst(5))),
      scalar("sync_dir") == directory.path
    else { throw CocoaError(.fileReadCorruptFile) }
    return uuid
  }

  public func withLock<T>(_ action: () throws -> T) throws -> T {
    let files = FileManager.default
    guard files.fileExists(atPath: profile.appendingPathComponent("installation.yaml").path) else { throw CocoaError(.fileNoSuchFile) }
    try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw CocoaError(.fileReadNoPermission) }
    let fd = open(directory.appendingPathComponent(".rill-exchange-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
    // A descriptor inherited across fork can outlive this operation.
    defer { _ = flock(fd, LOCK_UN) }
    return try action()
  }

  public func requestRefresh() throws {
    _ = try installation()
    try withLock { try Data().write(to: request, options: .atomic) }
  }

  public func handleRequest(_ refresh: () -> Bool) throws {
    guard FileManager.default.fileExists(atPath: request.path) else { return }
    _ = try installation()
    try withLock {
      guard FileManager.default.fileExists(atPath: request.path) else { return }
      guard refresh() else { throw CocoaError(.fileWriteUnknown) }
      try FileManager.default.removeItem(at: request)
    }
  }
}
