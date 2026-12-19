import Darwin
import Foundation
import RillInputMethodContracts
import RillInputMethodKit
import Testing

struct InputMethodUpdateTests {
  @MainActor @Test func engineStartupYieldsWhileWaitingAndHonorsDeadline() async throws {
    let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: profile) }
    let lock = try RimeEngineLock.startup.acquire(in: profile)
    defer { close(lock) }
    let missing = profile.appendingPathComponent("missing")
    await #expect(throws: RimeProfileImportError.installationBusy) {
      try await RimeEngine.startInputMethod(library: missing, directory: profile, timeout: .zero)
    }
    let unlock = Task { @MainActor in
      try await Task.sleep(for: .milliseconds(25))
      #expect(flock(lock, LOCK_UN) == 0)
    }
    await #expect(throws: RimeEngine.EngineError.dataUnavailable) {
      try await RimeEngine.startInputMethod(library: missing, directory: profile)
    }
    try await unlock.value
  }
}
