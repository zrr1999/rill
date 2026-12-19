import XCTest

@testable import RillMLXRuntime

final class SpeechWorkerMLXCachePolicyTests: XCTestCase {
  func testCacheLimitHonorsEveryRequestUpToTheWorkerCap() {
    let key = SpeechWorkerMLXCachePolicy.environmentKey
    let cap = 1_024 * 1_024 * 1_024
    let fallback = 256 * 1_024 * 1_024
    XCTAssertEqual(SpeechWorkerMLXCachePolicy.resolvedLimit(environment: [:]), fallback)
    for invalid in ["", "invalid", "-1", String(Int64.min), "9223372036854775808"] {
      XCTAssertEqual(SpeechWorkerMLXCachePolicy.resolvedLimit(environment: [key: invalid]), fallback, invalid)
    }
    var requests = Array(stride(from: 0, through: cap * 2, by: cap / 128))
    requests.append(contentsOf: [1, cap - 1, cap + 1, Int.max])
    for bytes in requests {
      XCTAssertEqual(SpeechWorkerMLXCachePolicy.resolvedLimit(environment: [key: String(bytes)]), min(bytes, cap), "\(bytes)")
    }
  }
}
