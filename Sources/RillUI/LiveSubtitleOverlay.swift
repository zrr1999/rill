import AppKit
import RillCore
import SwiftUI

extension Notification.Name {
  /// Posted by the live-subtitle overlay when the user asks to drop the
  /// recording duration limit; observed by the panel controller in RillApp.
  /// Defined once here so poster and observer share a single source of truth.
  public static let rillLiveSubtitleRemoveDurationLimitRequested = Notification.Name(
    "works.earendil.rill.live-subtitle.remove-duration-limit-requested"
  )
}

public enum LiveSubtitleOverlayMetrics {
  public static let minimumSurfaceWidth: CGFloat = compactSurfaceWidth
  public static let maximumSurfaceWidth: CGFloat = 360
  public static let minimumSurfaceHeight: CGFloat = 48
  // Reserve room for the countdown action as well as the timer and Esc hint.
  public static let compactSurfaceWidth: CGFloat = 248
  public static let compactSurfaceHeight: CGFloat = 48
  public static let expandedSurfaceWidth: CGFloat = 360
  public static let expandedSurfaceHeight: CGFloat = 96
  // Compatibility aliases for callers that still describe the text layout as standard.
  public static let standardSurfaceWidth = expandedSurfaceWidth
  public static let standardSurfaceHeight = expandedSurfaceHeight
  public static let compactCornerRadius: CGFloat = 24
  public static let standardCornerRadius: CGFloat = 20
  public static let shadowInsets = EdgeInsets(top: 16, leading: 16, bottom: 20, trailing: 16)
}

/// Shared bar geometry for the overlay waveform, so the observed-meter and
/// snapshot-driven render paths stay visually identical.
private enum LiveSubtitleWaveformMetrics {
  static let barCount = 12
  static let barWidth: CGFloat = 2
  static let barSpacing: CGFloat = 2
  static let minHeight: CGFloat = 3
  static let maxHeight: CGFloat = 20
}

public struct LiveSubtitleOverlay: View {
  @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

  public let snapshot: LiveSubtitleSnapshot
  public let language: AppLanguage
  private let expandedLayout: Bool
  private let includesShadow: Bool
  private let meterModel: VoiceActivityMeterModel?

  public init(
    snapshot: LiveSubtitleSnapshot,
    language: AppLanguage,
    expandedLayout: Bool? = nil,
    includesShadow: Bool = true,
    meterModel: VoiceActivityMeterModel? = nil
  ) {
    self.expandedLayout = expandedLayout ?? LiveSubtitlePresentationPolicy.usesExpandedLayout(snapshot)
    self.snapshot = snapshot
    self.language = language
    self.includesShadow = includesShadow
    self.meterModel = meterModel
  }

  public var body: some View {
    Group {
      if includesShadow {
        surface
          .padding(LiveSubtitleOverlayMetrics.shadowInsets)
      } else {
        surface
      }
    }
    .accessibilityElement(children: .contain)
  }

  private var surface: some View {
    Group {
      if let reason = snapshot.startFailure {
        recordingStartFailure(reason)
      } else if expandedLayout {
        expandedBody
      } else {
        compactBody
      }
    }
    .rillGlass(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
  }

  private func recordingStartFailure(_ reason: RecordingStartFailure) -> some View {
    let title = L10n.overlayText(.recordingStartFailureTitle, language: language)
    let detail = L10n.recordingStartFailure(reason).string(for: language)
    return HStack(alignment: .top, spacing: 10) {
      Image(systemName: RillSystemSymbol.exclamationmarkCircleFill.rawValue)
        .font(.title2)
        .foregroundStyle(.red)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        Text(detail).font(.callout)
      }
    }
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .onChange(of: snapshot.runID, initial: true) {
      AccessibilityNotification.Announcement("\(title). \(detail)").post()
    }
  }

  private var compactBody: some View {
    HStack(spacing: 6) {
      networkUsageDisclosure
      waveform
      Spacer(minLength: 2)
      recordingTimer
      if isAudioCaptureActive {
        escapeHint
      }
    }
    .padding(.horizontal, 12)
    .rillScaledFrame(
      width: LiveSubtitleOverlayMetrics.compactSurfaceWidth,
      minimumWidth: LiveSubtitleOverlayMetrics.compactSurfaceWidth,
      maximumWidth: LiveSubtitleOverlayMetrics.maximumSurfaceWidth,
      height: LiveSubtitleOverlayMetrics.compactSurfaceHeight,
      minimumHeight: LiveSubtitleOverlayMetrics.compactSurfaceHeight,
      maximumHeight: 64
    )
  }

  private var expandedBody: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        networkUsageDisclosure
        waveform
        Spacer(minLength: 2)
        recordingTimer
        if isAudioCaptureActive {
          escapeHint
        }
      }

      liveText
        .font(.callout.weight(.medium))
        .lineLimit(LiveSubtitlePresentationPolicy.standardLiveTextLineLimit)
        .truncationMode(
          LiveSubtitlePresentationPolicy.standardLiveTextPreservesLatestContent ? .head : .tail
        )
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .rillScaledFrame(
      width: LiveSubtitleOverlayMetrics.expandedSurfaceWidth,
      minimumWidth: LiveSubtitleOverlayMetrics.expandedSurfaceWidth,
      maximumWidth: 440,
      height: LiveSubtitleOverlayMetrics.expandedSurfaceHeight,
      minimumHeight: LiveSubtitleOverlayMetrics.expandedSurfaceHeight,
      maximumHeight: 128,
      alignment: .topLeading
    )
  }

  @ViewBuilder
  private var waveform: some View {
    if let meterModel {
      LiveSubtitleObservedWaveform(
        meterModel: meterModel,
        isActive: isAudioCaptureActive,
        accentColor: meterColor
      )
    } else {
      VoiceActivityIndicator(
        levelMeter: snapshot.levelMeter,
        isActive: isAudioCaptureActive,
        accentColor: meterColor,
        barCount: LiveSubtitleWaveformMetrics.barCount,
        barWidth: LiveSubtitleWaveformMetrics.barWidth,
        barSpacing: LiveSubtitleWaveformMetrics.barSpacing,
        minHeight: LiveSubtitleWaveformMetrics.minHeight,
        maxHeight: LiveSubtitleWaveformMetrics.maxHeight
      )
    }
  }

  private var networkUsageDisclosure: some View {
    let usage = snapshot.networkUsage ?? .unknown
    let showsTitle = expandedLayout
    let tint = networkUsageTint(usage)
    return HStack(spacing: 4) {
      Image(systemName: LiveSubtitleInteractionPolicy.networkDisclosureSymbolName(usage))
        .font(.caption2.weight(.semibold))
      if showsTitle {
        Text(
          LiveSubtitleInteractionPolicy.networkDisclosureShortTitle(
            usage,
            language: language
          )
        )
        .font(.caption2.weight(.medium))
      }
    }
    .foregroundStyle(tint)
    .padding(.horizontal, showsTitle ? 6 : 0)
    .frame(minWidth: 20, minHeight: 20)
    .fixedSize()
    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: RillRadius.chip, style: .continuous))
    .help(
      LiveSubtitleInteractionPolicy.networkDisclosureTitle(
        usage,
        language: language
      )
    )
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      Text(
        LiveSubtitleInteractionPolicy.networkDisclosureTitle(
          usage,
          language: language
        )
      )
    )
  }

  private func networkUsageTint(_ usage: LiveSubtitleNetworkUsage) -> Color {
    secondaryTextColor
  }

  private var liveText: Text {
    let confirmed = snapshot.confirmedText.trimmingCharacters(in: .whitespacesAndNewlines)
    let hypothesis = snapshot.hypothesisText.trimmingCharacters(in: .whitespacesAndNewlines)
    if confirmed.isEmpty {
      return Text(hypothesis).foregroundStyle(primaryTextColor)
    }
    if hypothesis.isEmpty {
      return Text(confirmed).foregroundStyle(primaryTextColor)
    }
    let confirmedText = Text(confirmed).foregroundStyle(primaryTextColor)
    let hypothesisText = Text(hypothesis).foregroundStyle(secondaryTextColor)
    return Text("\(confirmedText) \(hypothesisText)")
  }

  @ViewBuilder
  private var recordingTimer: some View {
    if isAudioCaptureActive {
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let state = LiveSubtitlePresentationPolicy.recordingTimerState(
          for: snapshot,
          now: context.date
        )
        HStack(spacing: 5) {
          if differentiateWithoutColor, let marker = timerMarker(state) {
            Image(systemName: marker.rawValue)
              .font(.caption2.weight(.semibold))
              .foregroundStyle(timerColor(state))
              .accessibilityHidden(true)
          }
          Text(recordingTimerTitle(state))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(timerColor(state))
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 48, alignment: .trailing)
            .help(recordingTimerAccessibilityLabel(state))
            .accessibilityLabel(Text(recordingTimerAccessibilityLabel(state)))

          if let state,
            state.isNearLimit,
            snapshot.canRemoveRecordingDurationLimit == true
          {
            Button(action: requestUnlimitedRecording) {
              Image(systemName: RillSystemSymbol.infinity.rawValue)
                .font(.caption2.weight(.bold))
                .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(timerColor(state))
            .background(timerColor(state).opacity(0.1), in: Circle())
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .help(
              L10n.overlayText(.liveSubtitleContinueWithoutLimitHelp, language: language)
            )
            .accessibilityLabel(
              Text(L10n.overlayText(.liveSubtitleContinueNoTimeLimit, language: language))
            )
          }
        }
      }
    }
  }

  private func recordingTimerTitle(
    _ state: LiveSubtitlePresentationPolicy.RecordingTimerState?
  ) -> String {
    guard let state else { return "0:00" }
    if state.isNearLimit, let remainingSeconds = state.remainingSeconds {
      return "−\(LiveSubtitlePresentationPolicy.formattedDuration(remainingSeconds))"
    }
    return LiveSubtitlePresentationPolicy.formattedDuration(state.elapsedSeconds)
  }

  private func recordingTimerAccessibilityLabel(
    _ state: LiveSubtitlePresentationPolicy.RecordingTimerState?
  ) -> String {
    guard let state else {
      return L10n.overlayText(.liveSubtitleRecordingJustStarted, language: language)
    }
    if state.isNearLimit, let remainingSeconds = state.remainingSeconds {
      let remaining = LiveSubtitlePresentationPolicy.formattedDuration(remainingSeconds)
      return L10n.liveSubtitleRemaining(remaining, language: language)
    }
    let elapsed = LiveSubtitlePresentationPolicy.formattedDuration(state.elapsedSeconds)
    return L10n.liveSubtitleRecorded(elapsed, language: language)
  }

  private func timerColor(
    _ state: LiveSubtitlePresentationPolicy.RecordingTimerState?
  ) -> Color {
    switch state?.warningLevel ?? .normal {
    case .normal:
      secondaryTextColor
    case .warning:
      .orange
    case .critical:
      .red
    }
  }

  private var escapeHint: some View {
    // Key-cap glyph: "esc" is the physical key name and is intentionally not
    // localized; the spoken label below is.
    Text("esc")
      .font(.caption2.monospaced().weight(.medium))
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: true, vertical: false)
      .padding(.horizontal, 6)
      .frame(height: 20)
      .rillGlass(in: RoundedRectangle(cornerRadius: RillRadius.chip, style: .continuous))
      .accessibilityLabel(
        Text(L10n.overlayText(.liveSubtitleEscapeHint, language: language))
      )
  }

  private func timerMarker(
    _ state: LiveSubtitlePresentationPolicy.RecordingTimerState?
  ) -> RillSystemSymbol? {
    switch state?.warningLevel ?? .normal {
    case .normal:
      nil
    case .warning:
      .exclamationmarkTriangle
    case .critical:
      .exclamationmarkOctagon
    }
  }

  private func requestUnlimitedRecording() {
    NotificationCenter.default.post(
      name: .rillLiveSubtitleRemoveDurationLimitRequested,
      object: snapshot.runID
    )
  }

  private var isAudioCaptureActive: Bool {
    LiveSubtitlePresentationPolicy.isAudioCaptureActive(phase: snapshot.phase)
  }

  private var meterColor: Color {
    snapshot.phase == .failed ? .red : Color(nsColor: .labelColor)
  }

  private var primaryTextColor: Color { Color(nsColor: .labelColor) }
  private var secondaryTextColor: Color { Color(nsColor: .secondaryLabelColor) }
  private var cornerRadius: CGFloat {
    expandedLayout
      ? LiveSubtitleOverlayMetrics.standardCornerRadius
      : LiveSubtitleOverlayMetrics.compactCornerRadius
  }
}

private struct LiveSubtitleObservedWaveform: View {
  @ObservedObject var meterModel: VoiceActivityMeterModel
  let isActive: Bool
  let accentColor: Color

  var body: some View {
    VoiceActivityIndicator(
      levelMeter: meterModel.levels,
      isActive: isActive,
      accentColor: accentColor,
      barCount: LiveSubtitleWaveformMetrics.barCount,
      barWidth: LiveSubtitleWaveformMetrics.barWidth,
      barSpacing: LiveSubtitleWaveformMetrics.barSpacing,
      minHeight: LiveSubtitleWaveformMetrics.minHeight,
      maxHeight: LiveSubtitleWaveformMetrics.maxHeight
    )
  }
}

enum LiveSubtitleInteractionPolicy {
  static func networkDisclosureTitle(
    _ usage: LiveSubtitleNetworkUsage,
    language: AppLanguage
  ) -> String {
    switch usage {
    case .offline: L10n.resource("LiveSubtitleOverlay.On.this.Mac.processed.locally").string(for: language)
    case .online: L10n.resource("LiveSubtitleOverlay.Network.steps.this.workflow.uses.a.network.service").string(for: language)
    case .unknown: L10n.resource("LiveSubtitleOverlay.Network.use.could.not.be.determined").string(for: language)
    }
  }

  static func networkDisclosureShortTitle(
    _ usage: LiveSubtitleNetworkUsage,
    language: AppLanguage
  ) -> String {
    switch usage {
    case .offline: L10n.resource("LiveSubtitleOverlay.On.this.Mac").string(for: language)
    case .online: L10n.resource("LiveSubtitleOverlay.Network.steps").string(for: language)
    case .unknown: L10n.resource("LiveSubtitleOverlay.Unknown").string(for: language)
    }
  }

  static func networkDisclosureSymbolName(_ usage: LiveSubtitleNetworkUsage) -> String {
    switch usage {
    case .offline: RillSystemSymbol.lockFill.rawValue
    case .online: RillSystemSymbol.network.rawValue
    case .unknown: RillSystemSymbol.questionmark.rawValue
    }
  }
}

public enum LiveSubtitlePresentationPolicy {
  enum RecordingTimerWarningLevel: Equatable {
    case normal
    case warning
    case critical
  }

  struct RecordingTimerState: Equatable {
    let elapsedSeconds: Int
    let maximumSeconds: Int?
    let remainingSeconds: Int?
    let warningLevel: RecordingTimerWarningLevel
    let isUnlimited: Bool

    var isNearLimit: Bool { warningLevel != .normal }
  }

  static let standardLiveTextLineLimit = 2
  static let standardLiveTextPreservesLatestContent = true

  public static func usesExpandedLayout(_ snapshot: LiveSubtitleSnapshot) -> Bool {
    if snapshot.startFailure != nil { return true }
    return snapshot.livePreviewPlacement == .overlay
      && isAudioCaptureActive(phase: snapshot.phase)
      && !snapshot.displayText.isEmpty
  }

  static func recordingTimerState(
    for snapshot: LiveSubtitleSnapshot,
    now: Date
  ) -> RecordingTimerState? {
    guard let startedAt = snapshot.recordingStartedAt else { return nil }
    let rawElapsed = now.timeIntervalSince(startedAt)
    guard rawElapsed.isFinite, rawElapsed <= Double(Int.max) else { return nil }
    let unboundedElapsedSeconds = max(0, Int(floor(rawElapsed)))
    guard let maximumDurationSeconds = snapshot.maximumRecordingDurationSeconds else {
      guard snapshot.recordingDurationIsUnlimited == true else {
        return RecordingTimerState(
          elapsedSeconds: unboundedElapsedSeconds,
          maximumSeconds: nil,
          remainingSeconds: nil,
          warningLevel: .normal,
          isUnlimited: false
        )
      }
      return RecordingTimerState(
        elapsedSeconds: unboundedElapsedSeconds,
        maximumSeconds: nil,
        remainingSeconds: nil,
        warningLevel: .normal,
        isUnlimited: true
      )
    }
    guard maximumDurationSeconds.isFinite,
      maximumDurationSeconds > 0,
      maximumDurationSeconds <= Double(Int.max)
    else { return nil }

    let maximumSeconds = max(1, Int(ceil(maximumDurationSeconds)))
    let elapsedSeconds = min(maximumSeconds, unboundedElapsedSeconds)
    let remainingSeconds = maximumSeconds - elapsedSeconds
    let warningWindowSeconds = min(30, max(10, Int(ceil(maximumDurationSeconds * 0.1))))
    let warningLevel: RecordingTimerWarningLevel
    if remainingSeconds <= 5 {
      warningLevel = .critical
    } else if remainingSeconds <= warningWindowSeconds {
      warningLevel = .warning
    } else {
      warningLevel = .normal
    }
    return RecordingTimerState(
      elapsedSeconds: elapsedSeconds,
      maximumSeconds: maximumSeconds,
      remainingSeconds: remainingSeconds,
      warningLevel: warningLevel,
      isUnlimited: false
    )
  }

  static func formattedDuration(_ totalSeconds: Int) -> String {
    let clampedSeconds = max(0, totalSeconds)
    let hours = clampedSeconds / 3_600
    let minutes = (clampedSeconds % 3_600) / 60
    let seconds = clampedSeconds % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
    return String(format: "%d:%02d", minutes, seconds)
  }

  public static func isAudioCaptureActive(phase: LiveSubtitlePhase) -> Bool {
    switch phase {
    case .preparing, .recording, .listening, .transcribing:
      true
    case .hidden, .finalizing, .processing, .failed:
      false
    }
  }

  static func statusSymbol(for phase: LiveSubtitlePhase) -> RillSystemSymbol {
    switch phase {
    case .preparing, .recording, .listening, .transcribing: .waveform
    case .finalizing: .forwardEnd
    case .processing: .textAlignLeft
    case .failed: .exclamationmarkCircleFill
    case .hidden: .circle
    }
  }

}
