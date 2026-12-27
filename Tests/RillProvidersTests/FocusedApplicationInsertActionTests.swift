import AppKit
import XCTest
@testable import RillCore
@testable import RillPlatform
@testable import RillProviders

final class FocusedApplicationInsertActionTests: XCTestCase {
  func testCommittedPasteRestoreFailureCrossesProviderBoundaryAsCommittedOutput() async throws {
    let pasteboard = await MainActor.run {
      SystemClipboardPort(
        pasteboard: NSPasteboard(
          name: .init("dev.rill.provider-tests.\(UUID().uuidString)")
        )
      )
    }
    try await pasteboard.writePlainText("original clipboard")
    let pasteProbe = FocusedApplicationPasteProbe()
    let focusIdentity = TextInjectionEngine.FocusIdentity(
      bundleIdentifier: "com.example.Editor",
      processIdentifier: 42
    )
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: TextInjectionEngine.FocusController(
        currentIdentity: { focusIdentity },
        activate: { _ in true }
      ),
      pasteCommandSender: {
        await pasteProbe.recordPaste()
        return true
      },
      temporaryClipboardRestorer: { _, expectedChangeCount in
        .writeFailed(retryChangeCount: expectedChangeCount + 1)
      }
    )
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let timeline = LocalTimeline(home: home)
    let action = FocusedApplicationInsertAction(engine: engine, timeline: timeline)
    let focus = FocusSnapshot(
      applicationName: "Editor",
      bundleIdentifier: "com.example.Editor",
      processIdentifier: 42,
      focusedRole: "AXTextArea",
      selectedText: "",
      secureInput: false
    )
    let context = ActionContext(
      runID: UUID(),
      workflow: WorkflowDefinition(
        name: "Insert",
        plan: WorkflowPlan(
          setup: WorkflowSetupPhase(speechRoute: WorkflowSpeechRoute(recognizerID: "test.recognizer")),
          process: WorkflowProcessPhase(steps: [
            WorkflowProcessStep(kind: .recognizeSpeech), WorkflowProcessStep(kind: .resolveUncertainty, uncertaintyPolicy: .init()),
            WorkflowProcessStep(kind: .applyVocabulary),
          ]),
          output: WorkflowOutputPhase(
            actions: [
              OutputActionReference(id: RecordActionID.focusedApplicationInsert)
            ], deliveryPolicy: .init(strategy: .immediate))),
        ui: WorkflowUIConfig(symbolName: "text.insert", accentColorName: "blue")
      ),
      contextSnapshot: ContextSnapshot(
        focus: focus,
        clipboard: SystemClipboardSnapshot(plainText: "", changeCount: 0)
      ),
      recognitionResult: RecognitionResult(rawText: "payload", bestText: "payload"),
      finalText: "payload",
      startedAt: Date(timeIntervalSince1970: 1),
      finishedAt: Date(timeIntervalSince1970: 2)
    )

    do {
      _ = try await action.execute(
        record: RecordDraft(
          payload: .text("payload"),
          provenance: RecordProvenance(
            source: RecordSourceIdentity(kind: .workflow)
          )
        ),
        context: context
      )
      XCTFail("A committed paste with failed clipboard recovery must report its fixed failure.")
    } catch let failure as CommittedOutputFailure {
      XCTAssertEqual(failure, .clipboardRestorationFailedAfterInjection)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let pasteCount = await pasteProbe.count()
    XCTAssertEqual(pasteCount, 1)
    let events = try timeline.read()
    XCTAssertEqual(events.map(\.kind), ["dictation.inserted"])
    XCTAssertEqual(events.first?.id, context.runID.uuidString)
    XCTAssertEqual(events.first?.ok, true, "Restoring the clipboard failed after insertion was committed")
  }
}

private actor FocusedApplicationPasteProbe {
  private var pasteCount = 0

  func recordPaste() {
    pasteCount += 1
  }

  func count() -> Int {
    pasteCount
  }
}
