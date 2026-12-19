import RillCore

public struct BuiltinContextProvider: Sendable {
  private let focusTracker: FocusTracker
  private let pasteboard: SystemClipboardPort

  public init(focusTracker: FocusTracker, pasteboard: SystemClipboardPort) {
    self.focusTracker = focusTracker
    self.pasteboard = pasteboard
  }

  public func capturePrivacyContext() async -> ContextSnapshot {
    let focus = await MainActor.run {
      focusTracker.capturePrivacyIdentity()
    }
    let descriptor = await pasteboard.currentDescriptor()
    return ContextSnapshot(focus: focus, clipboard: descriptor.policySnapshot)
  }

  public func captureContext(applying decision: PrivacyPolicyDecision) async -> ContextSnapshot {
    let expected = await focusTracker.capturePrivacyIdentitySample()
    if let context = await captureContext(applying: decision, ifFocusMatches: expected) {
      return context
    }
    return await capturePrivacyContext().applying(decision)
  }

  public func captureContext(
    applying decision: PrivacyPolicyDecision,
    ifFocusMatches expectedFocus: FocusPrivacyIdentitySample
  ) async -> ContextSnapshot? {
    let focus: FocusSnapshot
    if decision.redactedPromptVariables.contains(.selected) {
      let current = await focusTracker.capturePrivacyIdentitySample()
      guard current.hasSamePrivacyIdentity(as: expectedFocus) else { return nil }
      focus = current.focus
    } else {
      guard let current = await focusTracker.captureCurrent(ifFocusMatches: expectedFocus) else { return nil }
      focus = current
    }
    guard !Task.isCancelled else { return nil }
    let clipboard: SystemClipboardSnapshot
    if decision.redactedPromptVariables.contains(.clipboard) {
      let descriptor = await pasteboard.currentDescriptor()
      clipboard = descriptor.policySnapshot
    } else {
      clipboard = await pasteboard.privacySafeSnapshot()
    }
    guard !Task.isCancelled,
      await focusTracker.capturePrivacyIdentitySample().hasSamePrivacyIdentity(as: expectedFocus)
    else { return nil }
    return ContextSnapshot(focus: focus, clipboard: clipboard).applying(decision)
  }
}
