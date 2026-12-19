import XCTest
@testable import RillApp
import RillSpeechContracts

final class LocalSpeechPreparationProgressTests: XCTestCase {
  func testPreparationProgressIsMonotonicAcrossDownloadAndLoading() {
    for total: Int64 in 1...32 {
      var last = 0.0
      for phase in [SpeechWorkerProgress.Phase.downloading, .loading] {
        for completed in 0...total {
          let progress = AppBootstrap.localSpeechPreparationProgress(
            .init(phase: phase, completedUnitCount: completed, totalUnitCount: total)
          ).fractionCompleted
          let fraction = Double(completed) / Double(total)
          let expected = phase == .downloading ? 0.9 * fraction : 0.95 + 0.05 * fraction
          XCTAssertGreaterThanOrEqual(progress, last, "\(phase) \(completed)/\(total)")
          XCTAssertEqual(progress, expected, accuracy: 0.000_051)
          last = progress
        }
      }
      XCTAssertEqual(last, 1)
    }
  }
}
