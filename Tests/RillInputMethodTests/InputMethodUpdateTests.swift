import CRime
import Darwin
import Foundation
import RillInputMethodContracts
import Testing

@testable import RillInputMethodKit

struct InputMethodUpdateTests {
  @MainActor
  @Test(.enabled(if: ProcessInfo.processInfo.environment["RILL_IME_VALIDATION_BUNDLE"] != nil))
  func switchingClientsDefersDictionaryExportUntilTheLastSessionIsIdle() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["RILL_IME_VALIDATION_BUNDLE"])
    let contents = URL(fileURLWithPath: path).appendingPathComponent("Contents")
    let files = FileManager.default
    let profile = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.copyItem(at: contents.appendingPathComponent("Resources/DefaultProfile"), to: profile)
    defer { try? files.removeItem(at: profile) }
    let exchange = RimeDictionaryExchange(profile: profile)
    let installation = """
      installation_id: 'rill-\(UUID().uuidString.lowercased())'
      sync_dir: '\(exchange.directory.path)'
      """
    try installation.write(to: profile.appendingPathComponent("installation.yaml"), atomically: true, encoding: .utf8)
    let engine = try RimeEngine(library: contents.appendingPathComponent("Frameworks/librime.1.dylib"), directory: profile)
    defer { engine.shutdown() }
    engine.observeSyncRequests()
    func preedit(_ id: RillRimeSession) -> String? {
      guard let state = rill_rime_state(id) else { return nil }
      defer { rill_rime_free_state(state) }
      return state.pointee.preedit.map { String(cString: $0) } ?? ""
    }
    let firstID: RillRimeSession
    do {
      let first = RimeSession(engine: engine)
      firstID = first.id
      try #require(firstID != 0)
      for key in "ni".utf8 { _ = rill_rime_process_key(firstID, Int32(key), 0) }
      try #require(first.snapshot()?.preedit.isEmpty == false)
      try exchange.requestRefresh()
      withExtendedLifetime(first) {}
    }
    try #require(exchange.hasRequest)
    #expect(engine.activeSessions == 0)
    #expect(preedit(firstID) == "")
    let nextID: RillRimeSession
    do {
      let next = RimeSession(engine: engine)
      nextID = next.id
      try #require(nextID != 0)
      #expect(nextID != firstID)
      #expect(preedit(firstID) == nil)
      #expect(next.snapshot()?.preedit == "")
      #expect(next.snapshot()?.candidates.isEmpty == true)
      #expect(next.takeCommit() == nil)
      try await Task.sleep(for: .milliseconds(1_200))
      #expect(exchange.hasRequest)
      withExtendedLifetime(next) {}
    }
    #expect(exchange.hasRequest)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while exchange.hasRequest && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(!exchange.hasRequest)
    #expect(preedit(nextID) == nil)
  }

  @MainActor
  @Test(.enabled(if: ProcessInfo.processInfo.environment["RILL_IME_VALIDATION_BUNDLE"] != nil))
  func idleClientsWithoutSyncRetainWarmSessionPastOneSecond() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["RILL_IME_VALIDATION_BUNDLE"])
    let contents = URL(fileURLWithPath: path).appendingPathComponent("Contents")
    let files = FileManager.default
    let profile = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.copyItem(at: contents.appendingPathComponent("Resources/DefaultProfile"), to: profile)
    defer { try? files.removeItem(at: profile) }
    let engine = try RimeEngine(library: contents.appendingPathComponent("Frameworks/librime.1.dylib"), directory: profile)
    defer { engine.shutdown() }
    engine.observeSyncRequests()
    func preedit(_ id: RillRimeSession) -> String? {
      guard let state = rill_rime_state(id) else { return nil }
      defer { rill_rime_free_state(state) }
      return state.pointee.preedit.map { String(cString: $0) } ?? ""
    }
    let firstID: RillRimeSession
    do {
      let first = RimeSession(engine: engine)
      firstID = first.id
      try #require(firstID != 0)
      for key in "ni".utf8 { _ = rill_rime_process_key(firstID, Int32(key), 0) }
      withExtendedLifetime(first) {}
    }
    #expect(engine.activeSessions == 0)
    try await Task.sleep(for: .milliseconds(1_200))
    #expect(preedit(firstID) == "")
    let second = RimeSession(engine: engine)
    #expect(second.id != 0 && second.id != firstID)
    #expect(preedit(firstID) == nil)
    withExtendedLifetime(second) {}
  }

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
