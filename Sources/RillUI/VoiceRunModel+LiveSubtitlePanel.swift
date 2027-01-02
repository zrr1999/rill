import Foundation
import RillCore

extension VoiceRunModel {
  public func installLiveSubtitlePanelAction(
    _ action: @escaping @MainActor (LiveSubtitleSnapshot?, AppLanguage) -> Void
  ) {
    updateLiveSubtitlePanelAction = action
    syncLiveSubtitlePanel()
  }

  public func installLiveAudioCancellationAction(_ action: @escaping @MainActor (UUID?) -> Void) {
    updateLiveAudioCancellationAction = action
    hasSyncedLiveAudioCancellation = false
    syncLiveAudioCancellation()
  }

  func syncLiveAudioCancellation() {
    let runID = currentCaptureLiveSubtitleSnapshot.flatMap { snapshot in
      LiveSubtitlePresentationPolicy.isAudioCaptureActive(phase: snapshot.phase)
        ? snapshot.runID : nil
    }
    if hasSyncedLiveAudioCancellation, lastLiveAudioCancellationRunID == runID {
      return
    }
    hasSyncedLiveAudioCancellation = true
    lastLiveAudioCancellationRunID = runID
    updateLiveAudioCancellationAction?(runID)
  }
}
