import Darwin
import Foundation
import XCTest
import RillCore
@testable import RillPlatform

final class RecoveryDirectoryContentionTests: XCTestCase {
  @MainActor
  func testBusyStartupRequiresExistingKeyAndDoesNotReconcileUntilUnlocked() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x75, count: AESGCMDataProtector.keyByteCount))
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY)
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    defer { _ = close(descriptor) }
    XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
    // A regression to a blocking lock must fail this test rather than hang the suite.
    let watchdog = DispatchWorkItem { _ = flock(descriptor, LOCK_UN) }
    defer { watchdog.cancel() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: watchdog)

    XCTAssertTrue(EncryptedFailedAudioRecoveryStore.requiresExistingDataProtectionKey(directoryURL: directory))
    let pending = directory.appendingPathComponent("pending.vtaudio")
    try Data([7]).write(to: pending)
    XCTAssertThrowsError(try EncryptedFailedAudioRecoveryStore(directoryURL: directory, localDataProtector: protector)) {
      XCTAssertEqual($0 as? FailedAudioRecoveryError, .storageUnavailable)
    }
    XCTAssertEqual(try Data(contentsOf: pending), Data([7]))
    watchdog.cancel()
    XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
    try FileManager.default.removeItem(at: pending)
    XCTAssertFalse(EncryptedFailedAudioRecoveryStore.requiresExistingDataProtectionKey(directoryURL: directory))
    _ = try EncryptedFailedAudioRecoveryStore(directoryURL: directory, localDataProtector: protector)
  }

  func testBackgroundStartupRetriesAfterWriterReleasesLock() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY)
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    defer { _ = close(descriptor) }
    XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

    let protector = try AESGCMDataProtector(key: Data(repeating: 0x75, count: AESGCMDataProtector.keyByteCount))
    _ = try await Task.detached {
      try EncryptedFailedAudioRecoveryStore(
        directoryURL: directory, localDataProtector: protector, policy: .default,
        fileManager: .default, evictionFileOperations: .live,
        directoryLockHooks: .init(didObserveContention: {
          XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        }))
    }.value
    XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
  }
}
