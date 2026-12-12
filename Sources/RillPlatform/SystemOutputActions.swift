import Foundation
import RillCore

public struct SystemClipboardCopyAction: OutputAction {
  public let id = RecordActionID.systemClipboardCopy
  private let pasteboard: SystemClipboardPort

  public init(pasteboard: SystemClipboardPort) {
    self.pasteboard = pasteboard
  }

  public func execute(record: RecordDraft, context: ActionContext) async throws -> ActionResult {
    var captureTags = record.provenance.captureTags
    if context.workflow.excludesOutputFromRecordCapture,
      !captureTags.contains(.excludeFromWorkflowCapture)
    {
      captureTags.append(.excludeFromWorkflowCapture)
    }
    let snapshot: SystemClipboardSnapshot
    switch record.payload {
    case .text(let text):
      snapshot = SystemClipboardSnapshot(plainText: text, changeCount: 0)
    case .image(let data):
      snapshot = SystemClipboardSnapshot(
        plainText: "",
        imagePNGData: data,
        changeCount: 0
      )
    case .files(let files):
      snapshot = SystemClipboardSnapshot(
        plainText: "",
        fileURLs: files,
        changeCount: 0
      )
    }
    _ = await pasteboard.writeSnapshot(snapshot, captureTags: captureTags)
    return .copiedToClipboard
  }
}

public struct FocusedApplicationInsertAction: OutputAction {
  public let id = RecordActionID.focusedApplicationInsert
  private let engine: TextInjectionEngine
  private let cursorPreviewCoordinator: CursorTextPreviewCoordinator?

  public init(
    engine: TextInjectionEngine,
    cursorPreviewCoordinator: CursorTextPreviewCoordinator? = nil
  ) {
    self.engine = engine
    self.cursorPreviewCoordinator = cursorPreviewCoordinator
  }

  public func execute(record: RecordDraft, context: ActionContext) async throws -> ActionResult {
    if case .text(let text) = record.payload,
      context.workflow.resolvedLivePreviewPlacement == .cursor,
      let cursorPreviewCoordinator
    {
      switch await cursorPreviewCoordinator.commit(
        runID: context.runID,
        finalText: text
      ) {
      case .committed:
        noteDictationInsert(ok: true, context: context)
        return .injected
      case .useStandardInjection:
        break
      case .blocked:
        noteDictationInsert(ok: false, context: context)
        return .skipped(
          "The cursor preview target changed, so Rill did not overwrite its contents."
        )
      }
    }
    do {
      switch record.payload {
      case .text(let text):
        try await engine.inject(text, targetFocus: context.contextSnapshot.focus, runID: context.runID)
      case .image(let data):
        try await engine.injectClipboardSnapshot(
          SystemClipboardSnapshot(
            plainText: "",
            imagePNGData: data,
            changeCount: 0,
            captureTags: record.provenance.captureTags
          ),
          targetFocus: context.contextSnapshot.focus,
          runID: context.runID
        )
      case .files(let files):
        try await engine.injectClipboardSnapshot(
          SystemClipboardSnapshot(
            plainText: "",
            fileURLs: files,
            changeCount: 0,
            captureTags: record.provenance.captureTags
          ),
          targetFocus: context.contextSnapshot.focus,
          runID: context.runID
        )
      }
    } catch let error as TextInjectionEngine.InjectionError
      where error == .deliveredButClipboardRestorationFailed
    {
      // The paste command has already committed. Preserve that semantic
      // across the Platform -> Runtime boundary so callers never turn a
      // clipboard-recovery problem into a retryable output failure.
      noteDictationInsert(ok: true, context: context)
      throw CommittedOutputFailure.clipboardRestorationFailedAfterInjection
    } catch {
      noteDictationInsert(ok: false, context: context)
      throw error
    }
    noteDictationInsert(ok: true, context: context)
    return .injected
  }

  private func noteDictationInsert(ok: Bool, context: ActionContext) {
    let recognizesSpeech = context.workflow.plan.process.steps.first?.kind == .recognizeSpeech
    guard LocalTimeline.recordsDictation(titleKey: context.workflow.titleKey, recognizesSpeech: recognizesSpeech) else {
      return
    }
    LocalTimeline.note(kind: LocalTimeline.dictationInserted, id: context.runID.uuidString, ok: ok)
  }
}

extension TextInjectionEngine.InjectionError: OutputFailureDescribing {
  public var outputFailureDisposition: OutputFailureDisposition {
    switch self {
    case .accessibilityPermissionRequired, .unableToCreatePasteEvent,
      .protectedClipboardCannotBeReplaced, .clipboardChangedBeforeTemporaryWrite,
      .clipboardContentsCannotBePreserved, .temporaryClipboardTransactionInProgress,
      .targetFocusCannotBeVerified, .targetFocusActivationFailed:
      .notApplied
    case .unableToCreateKeyboardEvent, .targetFocusChanged, .deliveredButClipboardRestorationFailed:
      .unknown
    }
  }
}
