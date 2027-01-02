import AppKit
import Testing

@testable import RillInputMethodKit

struct CandidateWindowPlacementTests {
  private final class CountingPanel: NSPanel {
    var dismissals = 0
    var presentations = 0
    var frameUpdates = 0

    override func orderFrontRegardless() {
      presentations += 1
      super.orderFrontRegardless()
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
      frameUpdates += 1
      super.setFrame(frameRect, display: flag)
    }

    override func orderOut(_ sender: Any?) {
      dismissals += 1
      super.orderOut(sender)
    }
  }

  @Test @MainActor func composingUpdatesRowsWithoutReorderingOrMovingAStationaryPanel() throws {
    _ = NSApplication.shared
    let panel = CountingPanel(
      contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    let window = CandidateWindow(panel: panel)
    defer { window.hide() }
    let screen = try #require(NSScreen.main)
    let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
    func choices(_ words: [String], selected: Int) -> RimeSession.Snapshot {
      .init(
        preedit: "ni", caretUTF16: 2,
        candidates: words.map { .init(text: $0, comment: "") }, selected: selected)
    }
    window.show(choices(["你", "呢"], selected: 0), at: caret)
    let stack = try #require(panel.contentView?.subviews.first as? NSStackView)
    let row = try #require(stack.arrangedSubviews.first as? NSButton)
    let frameUpdates = panel.frameUpdates
    let frame = panel.frame
    window.show(choices(["尼", "你"], selected: 1), at: caret)
    #expect(panel.presentations == 1)
    #expect(panel.frameUpdates == frameUpdates)
    #expect(panel.contentView?.subviews.first === stack)
    #expect(stack.arrangedSubviews.first === row)
    #expect(row.title == "1  尼")
    #expect(row.toolTip == "尼")
    #expect(row.accessibilityLabel() == "1  尼")
    #expect(!row.isAccessibilitySelected())
    #expect(stack.arrangedSubviews.last?.isAccessibilitySelected() == true)

    window.show(choices(["输入法候选窗口"], selected: 0), at: caret.offsetBy(dx: 14, dy: 0))
    #expect(panel.frame.minX == frame.minX + 14)
    #expect(panel.frame.width > frame.width)
    #expect(panel.frame.height < frame.height)
    #expect(panel.frame.height == stack.fittingSize.height)
    #expect(panel.presentations == 1)
    let narrowFrameUpdates = panel.frameUpdates
    window.show(choices(["输入法候选窗口"], selected: 0), at: caret.offsetBy(dx: 14, dy: 0))
    #expect(panel.frameUpdates == narrowFrameUpdates)
    window.hide()
    window.show(choices(["你", "呢"], selected: 0), at: caret)
    #expect(panel.presentations == 2)
    #expect(panel.frame == frame)
    #expect(panel.frame.height == stack.fittingSize.height)
  }

  @Test @MainActor func emptyCandidatesDismissOnceWithoutQueryingTheClient() throws {
    _ = NSApplication.shared
    let panel = CountingPanel(
      contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    let window = CandidateWindow(panel: panel)
    defer { window.hide() }
    let empty = RimeSession.Snapshot(preedit: "", caretUTF16: 0, candidates: [], selected: 0)
    let composing = RimeSession.Snapshot(
      preedit: "ni", caretUTF16: 2, candidates: [.init(text: "你", comment: "")], selected: 0)
    let screen = try #require(NSScreen.main)
    let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
    var queries = 0
    func readCaret() -> NSRect {
      queries += 1
      return caret
    }

    window.show(empty, at: readCaret())
    #expect(panel.dismissals == 0)
    window.show(composing, at: readCaret())
    #expect(panel.isVisible)
    window.show(empty, at: readCaret())
    window.show(empty, at: readCaret())
    #expect(!panel.isVisible)
    #expect(panel.dismissals == 1)
    #expect(queries == 1)
    window.show(composing, at: .zero)
    #expect(!panel.isVisible)
    window.show(composing, at: caret)
    #expect(panel.isVisible)
  }

  private struct Screen: CandidateWindowPlacement.Screen {
    let frame: CGRect
    let visibleFrame: CGRect
  }
  private let builtIn = Screen(
    frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
    visibleFrame: CGRect(x: 0, y: 92, width: 1512, height: 857))
  private let external = Screen(
    frame: CGRect(x: -157, y: 982, width: 1920, height: 1080),
    visibleFrame: CGRect(x: -157, y: 982, width: 1920, height: 1080))

  @Test @MainActor func nativePanelFollowsDisplaysAndDoesNotJumpWhenTheCaretIsMissing() throws {
    let application = NSApplication.shared
    let existing = Set(application.windows.map(\.windowNumber))
    let candidates = CandidateWindow()
    defer { candidates.hide() }
    let snapshot = RimeSession.Snapshot(
      preedit: "nihao", caretUTF16: 5,
      candidates: [.init(text: "你好", comment: ""), .init(text: "拟好", comment: "")], selected: 0)
    let screens = NSScreen.screens
    #expect(!screens.isEmpty)
    for screen in screens {
      let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
      candidates.show(snapshot, at: caret)
      let panel = try #require(application.windows.first { !existing.contains($0.windowNumber) && $0.isVisible })
      #expect(screen.visibleFrame.contains(panel.frame))
      let frame = panel.frame
      candidates.show(snapshot, at: .zero)
      #expect(panel.frame == frame)
      #expect(panel.isVisible)
      candidates.hide()
      candidates.show(snapshot, at: .zero)
      #expect(!panel.isVisible)
      var fallbackQueries = 0
      candidates.show(
        snapshot, at: .zero,
        fallbackCaret: {
          fallbackQueries += 1
          return NSRect(origin: caret.origin, size: .zero)
        })
      #expect(fallbackQueries == 1)
      #expect(panel.isVisible)
      #expect(screen.visibleFrame.contains(panel.frame))
      let fallbackFrame = panel.frame
      candidates.show(
        snapshot, at: .zero,
        fallbackCaret: {
          fallbackQueries += 1
          return .zero
        })
      #expect(fallbackQueries == 2)
      #expect(panel.frame == fallbackFrame)
      #expect(panel.isVisible)
      candidates.hide()
      candidates.show(snapshot, at: .zero)
      #expect(!panel.isVisible)
      let pointer = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
      candidates.show(snapshot, at: .zero, pointerLocation: pointer)
      #expect(panel.isVisible)
      #expect(screen.visibleFrame.contains(panel.frame))
      candidates.hide()
    }
  }

  @Test func aKnownCaretOnlyQueriesTheContainingDisplaysVisibleFrame() {
    struct Display: CandidateWindowPlacement.Screen {
      let frame: CGRect
      var visibleFrame: CGRect {
        #expect(frame.contains(CGPoint(x: 600, y: 1300)))
        return frame
      }
    }
    func pointer() -> CGPoint {
      Issue.record("A valid or cached caret needs no pointer lookup")
      return .zero
    }
    var placement = CandidateWindowPlacement()
    let screens = [Display(frame: builtIn.frame), Display(frame: external.frame)]
    let caret = CGRect(x: 600, y: 1300, width: 0, height: 22)
    #expect(placement.resolve(caret, screens: screens, pointerLocation: pointer())?.visibleFrame == external.frame)
    #expect(placement.resolve(.zero, screens: screens, pointerLocation: pointer())?.caret == caret)
  }

  @Test func pointOnlyCaretKeepsCandidatesOnItsDisplay() throws {
    var placement = CandidateWindowPlacement()
    let caret = CGRect(x: 600, y: 1300, width: 0, height: 0)
    let resolved = placement.resolve(caret, screens: [builtIn, external])
    let anchor = try #require(resolved)
    #expect(anchor.visibleFrame == external.visibleFrame)
    #expect(external.visibleFrame.contains(anchor.frame(for: CGSize(width: 300, height: 200))))
  }

  @Test func freshFallbackMovesThePanelBeforeUsingCachedCoordinates() throws {
    var placement = CandidateWindowPlacement()
    let initial = CGRect(x: 400, y: 400, width: 0, height: 22)
    let moved = CGRect(x: 600, y: 1300, width: 0, height: 22)
    let screens = [builtIn, external]
    var fallbackQueries = 0
    let primary = placement.resolve(
      initial, screens: screens,
      fallbackCaret: {
        fallbackQueries += 1
        return moved
      })
    #expect(primary?.visibleFrame == builtIn.visibleFrame)
    #expect(fallbackQueries == 0)
    let updated = placement.resolve(
      .zero, screens: screens,
      fallbackCaret: {
        fallbackQueries += 1
        return moved
      })
    let anchor = try #require(updated)
    #expect(fallbackQueries == 1)
    #expect(external.visibleFrame.contains(anchor.frame(for: CGSize(width: 300, height: 200))))
    let cached = placement.resolve(.zero, screens: screens, fallbackCaret: { .zero })
    #expect(cached?.caret == moved)
  }

  @Test func zeroWidthCaretUsesItsDisplay() throws {
    var placement = CandidateWindowPlacement()
    let resolved = placement.resolve(CGRect(x: 600, y: 1300, width: 0, height: 22), screens: [builtIn, external])
    let anchor = try #require(resolved)
    #expect(anchor.visibleFrame == external.visibleFrame)
  }

  @Test func caretStraddlingStackedDisplaysUsesItsCenter() throws {
    let caret = CGRect(x: 600, y: 980, width: 1, height: 22)
    #expect(builtIn.frame.intersects(caret))
    #expect(external.frame.intersects(caret))
    var placement = CandidateWindowPlacement()
    let resolved = placement.resolve(caret, screens: [builtIn, external])
    let anchor = try #require(resolved)
    #expect(anchor.visibleFrame == external.visibleFrame)
    #expect(external.visibleFrame.contains(anchor.frame(for: CGSize(width: 300, height: 200))))
  }

  @Test(arguments: [
    CGRect.zero, CGRect.null,
    CGRect(x: 600, y: 1300, width: -1, height: 22),
    CGRect(x: 600, y: 1300, width: 1, height: -22),
    CGRect(x: 9999, y: 9999, width: 1, height: 22),
  ])
  func missingCaretKeepsOnlyTheCurrentCompositionAnchor(_ missing: CGRect) throws {
    var placement = CandidateWindowPlacement()
    #expect(placement.resolve(missing, screens: [builtIn, external]) == nil)
    let caret = CGRect(x: 600, y: 1300, width: 0, height: 22)
    _ = placement.resolve(caret, screens: [builtIn, external])
    let resolved = placement.resolve(missing, screens: [builtIn, external])
    let anchor = try #require(resolved)
    #expect(anchor.caret == caret)
    #expect(anchor.visibleFrame == external.visibleFrame)
    placement.reset()
    #expect(placement.resolve(missing, screens: [builtIn, external]) == nil)
  }

  @Test func missingCaretUsesThePointerWhenTheCompositionHasNoAnchor() throws {
    var placement = CandidateWindowPlacement()
    let screens = [builtIn, external]
    let resolved = placement.resolve(
      .zero, screens: screens, pointerLocation: CGPoint(x: 600, y: 1300))
    let anchor = try #require(resolved)
    #expect(anchor.visibleFrame == external.visibleFrame)
    let cached = placement.resolve(
      CGRect(x: 9999, y: 9999, width: 1, height: 22), screens: screens,
      pointerLocation: CGPoint(x: 400, y: 400))
    #expect(cached?.caret == CGRect(x: 600, y: 1300, width: 0, height: 0))
    let moved = placement.resolve(
      CGRect(x: 400, y: 400, width: 0, height: 22), screens: screens,
      pointerLocation: CGPoint(x: 600, y: 1300))
    #expect(moved?.visibleFrame == builtIn.visibleFrame)
    var unplaced = CandidateWindowPlacement()
    #expect(unplaced.resolve(.zero, screens: screens, pointerLocation: CGPoint(x: 9999, y: 9999)) == nil)
  }

  @Test func reportedCaretStaysAheadOfThePointer() throws {
    var placement = CandidateWindowPlacement()
    let caret = CGRect(x: 600, y: 1300, width: 0, height: 22)
    _ = placement.resolve(caret, screens: [builtIn, external])
    let resolved = placement.resolve(
      .zero, screens: [builtIn, external], pointerLocation: CGPoint(x: 400, y: 400))
    let anchor = try #require(resolved)
    #expect(anchor.caret == caret)
  }

  @Test func disconnectedDisplayDoesNotRedirectAnUnknownCaret() {
    var placement = CandidateWindowPlacement()
    _ = placement.resolve(CGRect(x: 600, y: 1300, width: 0, height: 22), screens: [builtIn, external])
    #expect(placement.resolve(.zero, screens: [builtIn]) == nil)
  }

  @Test func validCaretMovesToAnotherDisplayImmediately() throws {
    var placement = CandidateWindowPlacement()
    _ = placement.resolve(CGRect(x: 600, y: 1300, width: 0, height: 22), screens: [builtIn, external])
    let resolved = placement.resolve(CGRect(x: 400, y: 400, width: 0, height: 22), screens: [builtIn, external])
    let anchor = try #require(resolved)
    #expect(anchor.visibleFrame == builtIn.visibleFrame)
  }

  @Test func placementHandlesNegativeDisplayCoordinatesAndEdges() throws {
    let screen = Screen(
      frame: CGRect(x: -1920, y: -300, width: 1920, height: 1080),
      visibleFrame: CGRect(x: -1920, y: -270, width: 1920, height: 1020))
    let size = CGSize(width: 500, height: 220)
    for caret in [
      CGRect(x: -1910, y: -290, width: 0, height: 22),
      CGRect(x: -10, y: 740, width: 0, height: 22),
    ] {
      var placement = CandidateWindowPlacement()
      let resolved = placement.resolve(caret, screens: [builtIn, screen])
      let anchor = try #require(resolved)
      #expect(screen.visibleFrame.contains(anchor.frame(for: size)))
    }
  }
}
