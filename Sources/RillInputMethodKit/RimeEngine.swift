import CRime
import Darwin
import Foundation
import RillInputMethodContracts

@MainActor
public final class RimeEngine {
  public enum EngineError: Error { case dataUnavailable, alreadyRunning, libraryUnavailable }
  private let lockDescriptor: Int32
  private let exchange: RimeDictionaryExchange
  private var observing = false
  fileprivate(set) static var activeSessions = 0

  // Leave the input event loop responsive if a dictionary refresh owns the startup lock.
  public static func startInputMethod(library: URL, directory: URL, timeout: Duration = .seconds(5)) async throws -> RimeEngine {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
      try Task.checkCancellation()
      do {
        return try withStartupLock(in: directory) { try RimeEngine(library: library, directory: directory) }
      } catch RimeProfileImportError.installationBusy where ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  public static func refreshInHelper(library: URL, directory: URL) throws {
    try withStartupLock(in: directory) {
      let engine = try RimeEngine(library: library, directory: directory)
      defer {
        engine.shutdown()
        RimeEngineLock.release(engine.lockDescriptor)
      }
      try engine.refreshDictionaries()
    }
  }

  private static func withStartupLock<T>(in directory: URL, _ operation: () throws -> T) throws -> T {
    let fd = try RimeEngineLock.startup.acquire(in: directory)
    defer { RimeEngineLock.release(fd) }
    return try operation()
  }

  public init(library: URL, directory: URL) throws {
    exchange = RimeDictionaryExchange(profile: directory)
    guard
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("default.yaml").path)
    else {
      throw EngineError.dataUnavailable
    }
    do {
      lockDescriptor = try RimeEngineLock.engine.acquire(in: directory)
    } catch RimeProfileImportError.installationBusy {
      throw EngineError.alreadyRunning
    } catch {
      throw EngineError.dataUnavailable
    }
    let usesWanxiangCorrector = ["wanxiang.schema.yaml", "lua/typo_corrector.lua"].allSatisfy {
      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
    }
    guard rill_rime_open(library.path, directory.path, usesWanxiangCorrector ? Bundle.main.resourcePath : nil) != 0 else {
      RimeEngineLock.release(lockDescriptor)
      throw EngineError.libraryUnavailable
    }
  }

  public func observeSyncRequests() {
    observing = true
    DistributedNotificationCenter.default().addObserver(self, selector: #selector(refreshWhenIdle), name: RimeDictionaryExchange.notification, object: nil)
    refreshWhenIdle()
  }

  public func refreshDictionaries() throws {
    guard Self.activeSessions == 0 else { return }
    try exchange.handleRequest { rill_rime_sync_dictionaries() != 0 }
  }

  @objc fileprivate func refreshWhenIdle() { try? refreshDictionaries() }

  public func shutdown() {
    if observing { DistributedNotificationCenter.default().removeObserver(self) }
    rill_rime_close()
    // Held until process exit so a late IMK callback cannot race a deployment.
  }
}

@MainActor
final class RimeSession {
  struct Candidate {
    let text: String
    let comment: String
  }
  struct Snapshot {
    let preedit: String
    let caretUTF16: Int
    let candidates: [Candidate]
    let selected: Int
  }
  let id: RillRimeSession
  init() {
    id = rill_rime_create_session()
    if id != 0 { RimeEngine.activeSessions += 1 }
  }
  isolated deinit {
    if id != 0 {
      rill_rime_destroy_session(id)
      RimeEngine.activeSessions -= 1
      RillInputController.engine?.refreshWhenIdle()
    }
  }

  func snapshot() -> Snapshot? {
    guard id != 0, let pointer = rill_rime_state(id) else { return nil }
    defer { rill_rime_free_state(pointer) }
    let state = pointer.pointee
    let text = state.preedit.map { String(cString: $0) } ?? ""
    let prefix = String(decoding: text.utf8.prefix(max(0, Int(state.cursor))), as: UTF8.self)
    let candidates = (0..<Int(state.count)).map { index -> Candidate in
      let candidate = state.candidates[index]
      return Candidate(
        text: String(cString: candidate.text), comment: String(cString: candidate.comment))
    }
    return Snapshot(
      preedit: text, caretUTF16: prefix.utf16.count, candidates: candidates,
      selected: Int(state.selected))
  }

  func takeCommit() -> String? {
    guard id != 0, let pointer = rill_rime_take_commit(id) else { return nil }
    defer { rill_rime_free_text(pointer) }
    return String(cString: pointer)
  }
}
