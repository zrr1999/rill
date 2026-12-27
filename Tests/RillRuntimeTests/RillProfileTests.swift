import Foundation
import RillCore
import RillPersistence
import XCTest

@testable import RillPlatform

final class RillProfileTests: XCTestCase {
  func testDevelopmentProfileKeepsDailyDataAndCredentialsSeparate() throws {
    let daily = RillProfile(bundleIdentifier: "dev.zrr.Rill")
    let dev = RillProfile(bundleIdentifier: "dev.zrr.Rill.Dev")
    XCTAssertEqual(daily, .daily)
    XCTAssertEqual(dev, .development)
    XCTAssertEqual(RillProfile(bundleIdentifier: nil), dev)
    XCTAssertEqual(daily.recoveryPrefix, "rill-recovery-")
    XCTAssertEqual(daily.recognitionPrefix, "rill-recognition-")
    XCTAssertEqual(daily.credentialService, "dev.zrr.Rill.credentials")
    XCTAssertEqual(daily.dataKeyService, "dev.zrr.Rill.local-data-protection")
    XCTAssertNotEqual(dev.credentialService, daily.credentialService)
    XCTAssertNotEqual(dev.dataKeyService, daily.dataKeyService)

    let home = URL(filePath: "/Users/tester", directoryHint: .isDirectory)
    for (profile, folder, xdg) in [(daily, "Rill", "rill"), (dev, "Rill Dev", "rill-dev")] {
      let root = URL.applicationSupportDirectory.appending(path: folder)
      XCTAssertEqual(try SQLitePersistenceStore.defaultDatabaseURL(profile: profile).path, root.appending(path: "rill.sqlite").path)
      XCTAssertEqual(try EncryptedFailedAudioRecoveryStore.defaultDirectoryURL(profile: profile).path, root.appending(path: "FailedAudioRecovery").path)
      XCTAssertEqual(try EncryptedCorpusRecordingArchiveStore.defaultDirectoryURL(profile: profile).path, root.appending(path: "BenchmarkRecordings").path)
      let runtime = XDGWorkflowFileStore(profile: profile)
      XCTAssertEqual(runtime.configurationDirectoryURL.pathComponents.suffix(2), [xdg, "workflows"])
      XCTAssertEqual(runtime.stateDirectoryURL.pathComponents.suffix(2), [xdg, "workflows"])
      let workflows = XDGWorkflowFileStore(profile: profile, environment: [:], homeDirectoryURL: home)
      XCTAssertEqual(workflows.configurationDirectoryURL.path, home.appending(path: ".config/\(xdg)/workflows").path)
      XCTAssertEqual(workflows.stateDirectoryURL.path, home.appending(path: ".local/state/\(xdg)/workflows").path)
    }
  }

  func testStartupAndRecoveryClearLeaveOtherProfileAudioUntouched() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cutoff = Date().addingTimeInterval(RillTemporaryFileJanitor.defaultMinimumAge + 60)
    for (profile, other) in [(RillProfile.daily, RillProfile.development), (.development, .daily)] {
      let janitor = RillTemporaryFileJanitor(profile: profile, temporaryDirectory: directory)
      for owner in [profile, other] {
        try Data([1]).write(to: directory.appending(path: owner.recoveryPrefix + "retry.wav"))
        try Data([2]).write(to: directory.appending(path: owner.recognitionPrefix + "session.wav"))
      }
      XCTAssertEqual(janitor.cleanupRecoveryArtifacts().removedCount, 1)
      XCTAssertEqual(janitor.cleanupStartupOrphans(now: cutoff).removedCount, 1)
      XCTAssertEqual(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
        [other.recoveryPrefix + "retry.wav", other.recognitionPrefix + "session.wav"].sorted())
    }
  }
}
