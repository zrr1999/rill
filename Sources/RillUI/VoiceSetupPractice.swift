import Foundation
import RillCore

struct VoiceSetupPractice: Equatable {
  enum Phase: Equatable { case ready, recording, processing, result(String), retry }

  var runID: UUID?
  var phase: Phase = .ready

  mutating func handle(_ event: RillEvent) {
    guard let runID else { return }
    switch event {
    case .liveSubtitleUpdated(let snapshot) where snapshot.runID == runID && snapshot.phase == .recording && phase == .ready:
      phase = .recording
    case .recordingReleaseChanged(runID, let released):
      phase = released ? .processing : .recording
    case .runStarted(let run) where run.runID == runID:
      phase = .processing
    case .runCompleted(let summary) where summary.runID == runID:
      let text = summary.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
      phase = text.isEmpty ? .retry : .result(text)
      self.runID = nil
    case .runFailed(runID, _, _), .runDiscarded(runID):
      phase = .retry
      self.runID = nil
    case .runCancelled(let summary) where summary.runID == runID:
      self = Self()
    default: break
    }
  }
}

extension AppModel {
  public func beginVoiceSetupPractice(runID: UUID) -> WorkflowDefinition? {
    guard voiceSetupPresentation == .presented, voiceSetupReadiness.isComplete else { return nil }
    voiceSetupPractice = VoiceSetupPractice(runID: runID)
    return WorkflowDefinition(
      id: runID, name: L10n.text(.voiceSetupPracticeTitle, language: settings.language), trigger: .hotkey,
      plan: WorkflowPlan(
        setup: .init(speechRoute: .init(recognizerID: Self.localSpeechRecognizerID)),
        process: .init(steps: [.init(kind: .recognizeSpeech)]),
        output: .init(actions: [])
      ),
      ui: .init(symbolName: WorkflowUISymbol.micFill.rawValue, accentColorName: "red")
    )
  }
}
