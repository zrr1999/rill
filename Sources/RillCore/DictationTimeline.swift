import Foundation

/// Both capture and focused insertion use the workflow that was frozen for this run.
extension LocalTimeline {
  public static let dictationStarted = "dictation.started"
  public static let dictationSubmitted = "dictation.submitted"
  public static let dictationInserted = "dictation.inserted"

  public func noteDictation(_ kind: String, runID: UUID, workflow: WorkflowDefinition, ok: Bool? = nil) {
    let recognizesSpeech = workflow.plan.process.steps.first?.kind == .recognizeSpeech
    guard Self.recordsDictation(titleKey: workflow.titleKey, recognizesSpeech: recognizesSpeech) else { return }
    note(kind: kind, id: runID.uuidString, ok: ok)
  }

  /// Only dictation lifecycle markers are recorded. Voice assistant and command runs stay private.
  static func recordsDictation(titleKey: WorkflowTitleKey?, recognizesSpeech: Bool) -> Bool {
    guard recognizesSpeech else { return false }
    switch titleKey {
    case .voiceAssistant, .commandMode, .ambiguousDemoStack, .directDemoClipboard, .rewriteDemoStack,
      .recordDelivery:
      return false
    case .pushToTalkCapture, .pushToTalkPolish, .rawInput, .cleanInput, .speechRecognition,
      .bufferDictation, .bufferDraftDictation, .formalWriting, .smartCleanup, .translateInput,
      .localDictation, .cloudDictation, .streamingInput, nil:
      return true
    }
  }
}
