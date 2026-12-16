import Foundation
import RillCore

/// Only the caller's wait expires. A helper may be finishing a dictionary
/// write, so retain its slot and any private staging files until actual exit.
struct RimeHelper: Sendable {
  final class StagingDirectory: Sendable {
    let url: URL

    init(_ url: URL) throws {
      try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      self.url = url
    }

    deinit {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private let operations = BoundedOperation()

  func run(
    _ executable: URL, arguments: [String], directory: StagingDirectory? = nil, timeout: Duration
  ) async throws -> Bool {
    do {
      return try await operations.run(timeout: timeout) {
        try await Self.launch(executable, arguments: arguments, directory: directory)
      }
    } catch is OperationDeadlineError {
      return false
    }
  }

  @concurrent
  private static func launch(
    _ executable: URL, arguments: [String], directory: StagingDirectory?
  ) async throws -> Bool {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory?.url
    // Rime diagnostics can contain user phrases.
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try Task.checkCancellation()
    defer { withExtendedLifetime((process, directory)) {} }
    return try await withCheckedThrowingContinuation { continuation in
      process.terminationHandler = { process in
        continuation.resume(returning: process.terminationReason == .exit && process.terminationStatus == 0)
      }
      do { try process.run() } catch {
        process.terminationHandler = nil
        continuation.resume(throwing: error)
      }
    }
  }
}
