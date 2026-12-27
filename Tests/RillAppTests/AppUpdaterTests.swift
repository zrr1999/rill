import XCTest

@testable import RillApp

@MainActor
final class AppUpdaterTests: XCTestCase {
  func testUnconfiguredBundleCannotStartSparkle() {
    XCTAssertNil(AppUpdater(bundle: Bundle(for: Self.self)))
  }
}
