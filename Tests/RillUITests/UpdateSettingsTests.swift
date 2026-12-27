import XCTest

@testable import RillUI

@MainActor
final class UpdateSettingsTests: XCTestCase {
  func testOnlyExplicitNightlyOptsInAndReturningToStableRemovesIt() {
    for value in [nil, "new", "stable", "unknown"] {
      XCTAssertTrue(UpdateChannel(stored: value).allowedChannels.isEmpty)
    }
    var channels: [UpdateChannel] = []
    var downloads: [Bool] = []
    var checks = 0
    let updates = UpdateSettings(
      channel: UpdateChannel(stored: "nightly"), automaticallyDownloads: true,
      changeChannel: { channels.append($0) }, changeDownloads: { downloads.append($0) },
      checkForUpdates: { checks += 1 })
    XCTAssertEqual(updates.channel.allowedChannels, ["nightly"])
    updates.channel = .stable
    updates.channel = .stable
    XCTAssertEqual(channels, [.stable])
    XCTAssertTrue(updates.channel.allowedChannels.isEmpty)
    updates.automaticallyDownloads = false
    XCTAssertEqual(downloads, [false])
    updates.checkForUpdates()
    XCTAssertEqual(checks, 1)
  }
}
