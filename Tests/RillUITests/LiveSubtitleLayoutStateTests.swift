import Foundation
import Testing
import RillCore
@testable import RillUI

struct LiveSubtitleLayoutStateTests {
  @Test(arguments: 0..<16)
  func expansionIsLatchedOnlyForTheRunThatDisplayedText(sequence: Int) {
    var layout = LiveSubtitleLayoutState()
    let id = UUID()
    var hasDisplayedText = false
    for bit in 0..<4 {
      let showsText = sequence & (1 << bit) != 0
      layout.update(.init(runID: id, phase: .recording, hypothesisText: showsText ? "Rill" : ""))
      hasDisplayedText = hasDisplayedText || showsText
      #expect(layout.isExpanded == hasDisplayedText)
    }
    layout.update(.init(runID: id, phase: .finalizing))
    #expect(layout.isExpanded == hasDisplayedText)
    layout.update(.init(runID: UUID(), phase: .recording))
    #expect(!layout.isExpanded)
    layout.update(nil)
    #expect(!layout.isExpanded)
  }
}
