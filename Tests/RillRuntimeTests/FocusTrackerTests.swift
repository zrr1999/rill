import AppKit
import RillCore
import Testing
@testable import RillPlatform

@MainActor
struct FocusTrackerTests {
  @MainActor private final class Foreground {
    var focus = FocusSnapshot(
      applicationName: "Fixture", bundleIdentifier: "test.focus",
      processIdentifier: 42, focusedRole: nil, selectedText: "", secureInput: false)
  }

  @Test func processWithNoAccessibleFieldDoesNotFallBackToSystemFocus() async throws {
    // Use an owned, non-GUI child. Never query the user's actual foreground app.
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["1"]
    try child.run()
    let app = Foreground()
    app.focus.processIdentifier = child.processIdentifier
    let tracker = FocusTracker(identity: { app.focus })
    let result = await tracker.captureCurrent()
    #expect(result.processIdentifier == child.processIdentifier)
    #expect(result.focusedRole == nil)
    #expect(result.selectedText.isEmpty)
    while child.isRunning { try await Task.sleep(for: .milliseconds(25)) }
  }

  @Test func acceptsStableSelectionOnlyForTheSampledProcess() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { pid in
      #expect(pid == 42)
      return .init(role: "AXTextField", text: "fixture")
    }
    let result = await tracker.captureCurrent()
    #expect(result.selectedText == "fixture")
    #expect(result.focusedRole == "AXTextField")
  }

  @Test(arguments: [true, false]) func discardsChangedForegroundOrSecureInput(secure: Bool) async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { _ in
      await MainActor.run {
        if secure { app.focus.secureInput = true } else { app.focus.processIdentifier = 43 }
      }
      return .init(role: "AXTextField", text: "stale")
    }
    let expected = tracker.capturePrivacyIdentitySample()
    #expect(await tracker.captureCurrent(ifFocusMatches: expected) == nil)
  }

  @Test func slowSelectionTimesOutWithoutReturningItsText() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }, queryBudget: .milliseconds(10)) { _ in
      try? await Task.sleep(for: .seconds(2))
      return .init(role: "AXTextField", text: "late")
    }
    let snapshot = await tracker.captureCurrent()
    #expect(snapshot.selectedText.isEmpty)
    #expect(snapshot.focusedRole == nil)
  }

  @Test func rejectsSelectionWhenFocusChangesDuringClipboardProcessing() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { _ in .init(role: "AXTextField", text: "private") }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    #expect(board.setData(Data([1, 2, 3]), forType: .png))
    let port = SystemClipboardPort(
      pasteboard: board,
      imageProcessingGate: {
        await MainActor.run { app.focus.processIdentifier = 99 }
      })
    let provider = BuiltinContextProvider(focusTracker: tracker, pasteboard: port)
    let previous = tracker.capturePrivacyIdentitySample()
    let result = await provider.captureContext(applying: .init(), ifFocusMatches: previous)
    #expect(app.focus.processIdentifier == 99)
    #expect(result == nil)
  }

  @Test func unmatchedAndUnverifiableTargetsDoNotTriggerSelectionReads() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { _ in
      Issue.record("The query must be pinned to the expected process")
      return nil
    }
    let expected = tracker.capturePrivacyIdentitySample()
    app.focus.processIdentifier = nil
    #expect(await tracker.captureCurrent(ifFocusMatches: expected) == nil)
    #expect(await tracker.captureCurrent().selectedText.isEmpty)
  }

  @Test func unguardedRequestFallsBackToCurrentIdentityAfterActivation() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { _ in
      await MainActor.run { app.focus.processIdentifier = 77 }
      return .init(role: "AXTextField", text: "old")
    }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let provider = BuiltinContextProvider(focusTracker: tracker, pasteboard: SystemClipboardPort(pasteboard: board))
    let context = await provider.captureContext(applying: .init())
    #expect(context.focus.processIdentifier == 77)
    #expect(context.focus.selectedText.isEmpty)
  }

  @Test func secureAndRedactedContextsNeverReadSelection() async {
    let app = Foreground()
    let tracker = FocusTracker(identity: { app.focus }) { _ in
      Issue.record("Selection query must not run")
      return nil
    }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let provider = BuiltinContextProvider(focusTracker: tracker, pasteboard: SystemClipboardPort(pasteboard: board))
    let result = await provider.captureContext(applying: .init(redactedPromptVariables: [.selected, .clipboard]))
    #expect(result.focus.selectedText.isEmpty)
    app.focus.secureInput = true
    #expect(await tracker.captureCurrent().selectedText.isEmpty)
  }
}
