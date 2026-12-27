import Foundation
import Testing
@testable import RillPlatform

struct RimeHelperTests {
  private let success = URL(fileURLWithPath: "/usr/bin/true")

  @Test func reportsFailureAndAllowsRetryAfterLaunchError() async throws {
    let helper = RimeHelper()
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    await #expect(throws: (any Error).self) {
      try await helper.run(missing, arguments: [], timeout: .seconds(2))
    }
    let failure = URL(fileURLWithPath: "/usr/bin/false")
    #expect(try await !helper.run(failure, arguments: [], timeout: .seconds(2)))
    #expect(try await helper.run(success, arguments: [], timeout: .seconds(2)))
  }

  @Test(arguments: [false, true])
  func delayedChildKeepsStagingAndSlotUntilExit(cancel: Bool) async throws {
    let helper = RimeHelper()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let started = url.appendingPathComponent("started")
    let task = Task {
      let directory = try RimeHelper.StagingDirectory(url)
      return try await helper.run(
        URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "touch started && exec /bin/sleep 1"],
        directory: directory, timeout: cancel ? .seconds(5) : .milliseconds(400))
    }
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: started.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(FileManager.default.fileExists(atPath: started.path))
    if cancel {
      task.cancel()
      await #expect(throws: CancellationError.self) { try await task.value }
    } else {
      #expect(try await !task.value)
    }
    #expect(FileManager.default.fileExists(atPath: started.path))
    #expect(try await !helper.run(success, arguments: [], timeout: .seconds(1)))
    for _ in 0..<200 where FileManager.default.fileExists(atPath: url.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try await helper.run(success, arguments: [], timeout: .seconds(2)))
  }
}
