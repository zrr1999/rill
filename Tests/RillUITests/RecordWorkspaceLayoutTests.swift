import XCTest

@testable import RillUI

final class RecordWorkspaceLayoutTests: XCTestCase {
  func testSplitThresholdAndSelectionDetermineTheVisiblePanesAtEveryWidth() {
    let threshold = RecordWorkspaceLayoutPolicy.splitMinimumWidth
    for width in stride(from: CGFloat.zero, through: 2 * threshold, by: 0.5) {
      for selected in [false, true] {
        let mode = RecordWorkspaceLayoutPolicy.presentation(availableWidth: width, hasSelectedRecord: selected)
        XCTAssertEqual(mode, width >= threshold ? .split : (selected ? .inspector : .list), "width=\(width), selected=\(selected)")
      }
    }
  }
}
