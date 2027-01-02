import ApplicationServices
import Foundation
import RillCore

struct HotkeyEventTapHealthChecker<Handle> {
  let isValid: (Handle) -> Bool
  let isEnabled: (Handle) -> Bool
  let enable: (Handle) -> Void

  func ensureAvailable(_ handle: Handle) -> Bool {
    guard isValid(handle) else { return false }
    if !isEnabled(handle) {
      enable(handle)
    }
    return isValid(handle) && isEnabled(handle)
  }
}

private extension HotkeyEventTapHealthChecker where Handle == CFMachPort {
  static var system: Self {
    Self(
      isValid: { CFMachPortIsValid($0) },
      isEnabled: { CGEvent.tapIsEnabled(tap: $0) },
      enable: { CGEvent.tapEnable(tap: $0, enable: true) }
    )
  }
}

public final class HotkeyEventTap: GlobalInputSource, @unchecked Sendable {
  public typealias PushToTalkGesture = RillCore.PushToTalkGesture
  public typealias Event = GlobalInputEvent

  static let escapeKeyCode: CGKeyCode = 53
  static let legacyPushToTalkKeyCode: CGKeyCode = 49
  static let legacyPushToTalkModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
  static let functionKeyCode: CGKeyCode = 63
  static let globeKeyCode: CGKeyCode = 179
  private static let callback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
      return Unmanaged.passUnretained(event)
    }

    let tap = Unmanaged<HotkeyEventTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(type: type, event: event)
  }

  private let lock = NSLock()
  private var continuations: [UUID: AsyncStream<Event>.Continuation] = [:]
  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var eventTapRunLoop: CFRunLoop?
  private var eventTapThread: Thread?
  private var retainedSelfPointer: UnsafeMutableRawPointer?
  private var recordPanelShortcutEnabled = false
  private var draftEditorActive = false
  private var recordPanelShortcutRecordingSuspensions: Set<UUID> = []
  private var recordPanelShortcutRecordingCommitKeyCodes: [UUID: CGKeyCode] = [:]
  private var recordPanelHotkeyBinding: HotkeyBindingDescriptor = .doubleCommand
  private var doubleCommandTapRecognizer = DoubleCommandTapRecognizer()
  private var bufferOutputBinding: HotkeyBindingDescriptor = .keyboardShortcut(.outputNext)
  private var screenshotBinding: HotkeyBindingDescriptor?
  private var screenshotRecognizer = RecordPanelShortcutRecognizer()
  private var bufferOutputRecognizer = RecordPanelShortcutRecognizer()
  private var recordPanelShortcutRecognizer = RecordPanelShortcutRecognizer()
  private var pushToTalkRecognizer = PushToTalkGestureRecognizer()
  private var liveAudioEscapeRecognizer = LiveAudioEscapeRecognizer()
  private let monotonicClock = ContinuousClock()
  typealias TapFactory = @Sendable (CGEventMask, UnsafeMutableRawPointer) -> CFMachPort?
  private let makeTap: TapFactory
  private let installTimeout: DispatchTimeInterval
  private let eventTapHealthChecker: HotkeyEventTapHealthChecker<CFMachPort>
  private let physicalKeyStateProvider: @Sendable (CGKeyCode) -> Bool
  private let pushToTalkGestureStateProvider: @Sendable (PushToTalkGesture) -> Bool

  public convenience init() {
    self.init(physicalKeyStateProvider: { CGEventSource.keyState(.combinedSessionState, key: $0) })
  }

  private static func systemTap(_ mask: CGEventMask, _ pointer: UnsafeMutableRawPointer) -> CFMachPort? {
    CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: Self.callback,
      userInfo: pointer
    )
  }

  init(
    physicalKeyStateProvider: @escaping @Sendable (CGKeyCode) -> Bool,
    pushToTalkGestureStateProvider: @escaping @Sendable (PushToTalkGesture) -> Bool =
      HotkeyEventTap.systemPushToTalkGestureIsActive,
    installTimeout: DispatchTimeInterval = .seconds(1),
    healthChecker: HotkeyEventTapHealthChecker<CFMachPort> = .system,
    makeTap: @escaping TapFactory = HotkeyEventTap.systemTap
  ) {
    self.makeTap = makeTap
    self.installTimeout = installTimeout
    eventTapHealthChecker = healthChecker
    self.physicalKeyStateProvider = physicalKeyStateProvider
    self.pushToTalkGestureStateProvider = pushToTalkGestureStateProvider
  }

  deinit {
    uninstall()
  }

  public func stream() -> AsyncStream<Event> {
    let id = UUID()
    return AsyncStream { continuation in
      withLock {
        continuations[id] = continuation
      }
      continuation.onTermination = { [weak self, id] _ in
        self?.removeContinuation(id)
      }
    }
  }

  /// Enables global Escape cancellation while a live-audio run owns capture,
  /// including its hidden release tail. Idle Escape events keep flowing to
  /// the foreground application unchanged.
  public func setLiveAudioEscapeCancellationRunID(_ runID: UUID?) {
    withLock {
      liveAudioEscapeRecognizer.setActiveRunID(runID)
    }
  }

  public func setRecordPanelHotkeyBinding(_ binding: HotkeyBindingDescriptor) {
    withLock {
      switch binding {
      case .doubleCommand:
        recordPanelHotkeyBinding = binding
      case .keyboardShortcut(let shortcut) where GlobalHotkeyPolicy.accepts(shortcut):
        recordPanelHotkeyBinding = binding
      case .keyboardShortcut:
        recordPanelHotkeyBinding = .doubleCommand
      }
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
    }
  }

  package func setScreenshotShortcut(_ shortcut: KeyboardShortcut?) {
    withLock {
      screenshotBinding = shortcut.flatMap { GlobalHotkeyPolicy.acceptsScreenshot($0) ? .keyboardShortcut($0) : nil }
      screenshotRecognizer.reset()
    }
  }

  public func setBufferOutputHotkeyBinding(_ binding: HotkeyBindingDescriptor) {
    withLock {
      guard case .keyboardShortcut(let shortcut) = binding, GlobalHotkeyPolicy.accepts(shortcut) else { return }
      bufferOutputBinding = binding
      bufferOutputRecognizer.reset()
    }
  }

  /// Enables only the record-panel shortcut route. The shared event tap and
  /// push-to-talk recognizer remain active so turning system clipboard capture
  /// off does not disable voice input.
  public func setRecordPanelShortcutEnabled(_ enabled: Bool) {
    withLock {
      recordPanelShortcutEnabled = enabled
      if !enabled {
        recordPanelShortcutRecognizer.reset()
        doubleCommandTapRecognizer.reset()
      }
    }
  }

  /// Temporarily gives an in-app shortcut recorder ownership of new global
  /// shortcut presses. A push-to-talk gesture that was already active keeps
  /// its release route so opening the recorder can never strand a capture.
  public func beginRecordPanelShortcutRecording() -> UUID {
    let suspensionID = UUID()
    withLock {
      recordPanelShortcutRecordingSuspensions.insert(suspensionID)
      recordPanelShortcutRecordingCommitKeyCodes.removeValue(forKey: suspensionID)
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
    }
    return suspensionID
  }

  /// Releases one recorder lease. Repeated or stale releases are harmless,
  /// and the capture preference remains the authoritative feature-level gate.
  public func endRecordPanelShortcutRecording(_ suspensionID: UUID) {
    withLock {
      guard recordPanelShortcutRecordingSuspensions.remove(suspensionID) != nil else {
        return
      }
      recordPanelShortcutRecordingCommitKeyCodes.removeValue(forKey: suspensionID)
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
    }
  }

  /// Transfers a recorder lease to the event tap until the physical commit
  /// key is released. Repeats and the matching key-up are consumed by this
  /// latch, and new push-to-talk presses remain suspended until it retires.
  public func commitRecordPanelShortcutRecording(
    _ suspensionID: UUID,
    keyCode: UInt16
  ) {
    withLock {
      guard recordPanelShortcutRecordingSuspensions.contains(suspensionID) else {
        return
      }
      let commitKeyCode = CGKeyCode(keyCode)
      if physicalKeyStateProvider(commitKeyCode) {
        recordPanelShortcutRecordingCommitKeyCodes[suspensionID] = commitKeyCode
      } else {
        // The event tap can observe a fast key-up before the main thread
        // commits the recorder decision. Retire that lease immediately;
        // no later key-up exists to release a commit latch safely.
        recordPanelShortcutRecordingSuspensions.remove(suspensionID)
        recordPanelShortcutRecordingCommitKeyCodes.removeValue(forKey: suspensionID)
      }
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
    }
  }

  public func setDraftEditorActive(_ active: Bool) {
    withLock {
      draftEditorActive = active
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
      bufferOutputRecognizer.reset()
    }
  }

  public func isPushToTalkGestureActive(_ gesture: PushToTalkGesture) -> Bool {
    withLock {
      guard pushToTalkRecognizer.activeGesture == gesture else { return false }
      // Observed key-up owns the release even if session flags remain set.
      // Only an interrupted tap needs a physical sample to fill an event gap.
      if pushToTalkRecognizer.interruptedActiveGesture == gesture {
        return pushToTalkGestureStateProvider(gesture)
      }
      return true
    }
  }

  private static func systemPushToTalkGestureIsActive(_ gesture: PushToTalkGesture) -> Bool {
    switch gesture {
    case .fnHold:
      return CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
    case .controlOptionShiftSpace:
      let flags = CGEventSource.flagsState(.combinedSessionState)
      let relevantFlags = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
      return relevantFlags == Self.legacyPushToTalkModifiers
        && CGEventSource.keyState(.combinedSessionState, key: Self.legacyPushToTalkKeyCode)
    }
  }
}

extension HotkeyEventTap {
  @discardableResult
  public func install() -> Bool {
    if let existingTap = withLock({ eventTap }) {
      let isAvailable = eventTapHealthChecker.ensureAvailable(existingTap)
      if !isAvailable {
        requestEventTapTeardown(expectedTap: existingTap)
      }
      return isAvailable
    }

    let installationSemaphore = DispatchSemaphore(value: 0)
    let thread = Thread { [weak self] in
      self?.runEventTapLoop(installationSemaphore: installationSemaphore)
    }
    thread.name = "dev.rill.hotkey-event-tap"
    let reserved = withLock {
      guard eventTapThread == nil else { return false }
      eventTapThread = thread
      return true
    }
    guard reserved else { return false }
    thread.start()
    _ = installationSemaphore.wait(timeout: .now() + installTimeout)
    // Publication and cancellation compete under the same lock. A timed-out
    // system call retains its one slot until it returns and discards its port.
    return withLock {
      guard eventTapThread === thread else { return false }
      if eventTap != nil { return true }
      thread.cancel()
      return false
    }
  }

  public func uninstall() {
    let teardownState = withLock { () -> (CFMachPort?, CFRunLoop?, Thread?) in
      if eventTap == nil { eventTapThread?.cancel() }
      return (eventTap, eventTapRunLoop, eventTapThread)
    }
    guard let tap = teardownState.0 else {
      return
    }
    guard let runLoop = teardownState.1 else {
      teardownEventTap(on: nil, expectedTap: tap)
      return
    }

    if Thread.current == teardownState.2 {
      teardownEventTap(on: runLoop, expectedTap: tap)
      return
    }

    let teardownSemaphore = DispatchSemaphore(value: 0)
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
      self?.teardownEventTap(on: runLoop, expectedTap: tap)
      teardownSemaphore.signal()
    }
    CFRunLoopWakeUp(runLoop)
    if teardownSemaphore.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
      // The run loop can exit after the state snapshot but before the
      // scheduled block runs. Fall back to idempotent direct teardown
      // instead of waiting forever on a stopped run loop.
      teardownEventTap(on: nil, expectedTap: tap)
      CFRunLoopWakeUp(runLoop)
    }
  }

  private func runEventTapLoop(installationSemaphore: DispatchSemaphore) {
    autoreleasepool {
      let runLoop = CFRunLoopGetCurrent()
      let retainedPointer = Unmanaged.passRetained(self).toOpaque()
      let eventMask =
        CGEventMask(1 << CGEventType.keyDown.rawValue)
        | CGEventMask(1 << CGEventType.keyUp.rawValue)
        | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        | CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
        | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
        | CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
        | CGEventMask(1 << CGEventType.scrollWheel.rawValue)
      let tap = makeTap(eventMask, retainedPointer)
      guard let tap, !Thread.current.isCancelled, eventTapHealthChecker.ensureAvailable(tap),
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
      else {
        if let tap { CFMachPortInvalidate(tap) }
        Unmanaged<HotkeyEventTap>.fromOpaque(retainedPointer).release()
        withLock { eventTapThread = nil }
        installationSemaphore.signal()
        return
      }

      CFRunLoopAddSource(runLoop, source, .commonModes)
      let published = withLock {
        guard !Thread.current.isCancelled else {
          eventTapThread = nil
          return false
        }
        eventTap = tap
        runLoopSource = source
        eventTapRunLoop = runLoop
        retainedSelfPointer = retainedPointer
        return true
      }
      installationSemaphore.signal()
      guard published else {
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        CFMachPortInvalidate(tap)
        Unmanaged<HotkeyEventTap>.fromOpaque(retainedPointer).release()
        return
      }
      defer {
        teardownEventTap(on: runLoop, expectedTap: tap)
      }
      CFRunLoopRun()
    }
  }

  private func requestEventTapTeardown(expectedTap: CFMachPort) {
    let teardownState = withLock { () -> (CFRunLoop?, Thread?) in
      (eventTapRunLoop, eventTapThread)
    }
    guard let runLoop = teardownState.0 else {
      teardownEventTap(on: nil, expectedTap: expectedTap)
      return
    }
    if Thread.current == teardownState.1 || teardownState.1?.isFinished == true {
      teardownEventTap(on: runLoop, expectedTap: expectedTap)
      return
    }
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
      self?.teardownEventTap(on: runLoop, expectedTap: expectedTap)
    }
    CFRunLoopWakeUp(runLoop)
  }

  private func teardownEventTap(on runLoop: CFRunLoop?, expectedTap: CFMachPort) {
    let state = withLock {
      () -> (CFMachPort, CFRunLoopSource?, UnsafeMutableRawPointer?)? in
      guard let currentTap = eventTap, currentTap === expectedTap else { return nil }
      resetRecognizersForEventTapTeardown()
      let state = (currentTap, runLoopSource, retainedSelfPointer)
      eventTap = nil
      runLoopSource = nil
      eventTapRunLoop = nil
      eventTapThread = nil
      retainedSelfPointer = nil
      return state
    }
    guard let state else { return }
    let tap = state.0
    if let runLoop, let source = state.1 {
      CFRunLoopRemoveSource(runLoop, source, .commonModes)
    }
    // Invalidating the Mach port also invalidates its run-loop source, so
    // the bounded direct fallback does not need to remove that source from
    // a run loop that may already have stopped on another thread.
    CFMachPortInvalidate(tap)
    emit(.globalInputUnavailable)
    if let pointer = state.2 {
      Unmanaged<HotkeyEventTap>.fromOpaque(pointer).release()
    }
    if let runLoop {
      CFRunLoopStop(runLoop)
    }
  }

  private func resetRecognizersForEventTapTeardown() {
    // A committed recorder lease can only finish by observing its key-up.
    // Once this tap is gone, retaining that lease would disable the panel
    // route forever after reinstall. Keep still-active UI recorder leases,
    // whose owner can end them explicitly, but retire every committed one.
    releaseCommittedRecordPanelShortcutRecordingSuspensions { _ in true }
    doubleCommandTapRecognizer.reset()
    recordPanelShortcutRecognizer.reset()
    screenshotRecognizer.reset()
    bufferOutputRecognizer.reset()
    liveAudioEscapeRecognizer.reset()
    _ = pushToTalkRecognizer.interrupt()
  }

  private func prepareRecognizersForEventTapRecovery() -> Event? {
    // A timeout can consume the physical key-up. Release only commits whose
    // key is already up; a still-held key keeps its latch so autorepeat cannot
    // trigger the newly installed panel binding after the tap is re-enabled.
    // A second check after re-enabling closes the interval between this sample
    // and `CGEvent.tapEnable`, where a release would otherwise remain unseen.
    releaseCommittedRecordPanelShortcutRecordingSuspensions {
      !physicalKeyStateProvider($0)
    }
    recordPanelShortcutRecognizer.reset()
    screenshotRecognizer.reset()
    bufferOutputRecognizer.reset()
    doubleCommandTapRecognizer.reset()
    liveAudioEscapeRecognizer.resetLatch()
    let activeGesture = pushToTalkRecognizer.activeGesture
    let shouldPreserveActiveTrigger =
      activeGesture.map {
        pushToTalkGestureStateProvider($0)
      } ?? false
    return pushToTalkRecognizer.interrupt(
      preservingActiveTrigger: shouldPreserveActiveTrigger
    )
  }

  private func completeRecognizersForEventTapRecovery() {
    // The tap is enabled before this sample. Commits and an interrupted
    // push-to-talk gesture that went up during re-enable can no longer receive
    // their physical release, so retire those latches now. The interruption
    // already published the push-to-talk release; clearing that latch here must
    // remain silent. Still-held inputs stay latched until the recovered tap
    // observes their future key-up.
    releaseCommittedRecordPanelShortcutRecordingSuspensions {
      !physicalKeyStateProvider($0)
    }
    guard let interruptedGesture = pushToTalkRecognizer.interruptedActiveGesture else { return }
    guard !pushToTalkGestureStateProvider(interruptedGesture) else { return }
    pushToTalkRecognizer.clearInterruptedActiveTrigger()
  }

  private func releaseCommittedRecordPanelShortcutRecordingSuspensions(
    where shouldRelease: (CGKeyCode) -> Bool
  ) {
    let releasableSuspensions =
      recordPanelShortcutRecordingCommitKeyCodes
      .compactMap { suspensionID, keyCode in
        shouldRelease(keyCode) ? suspensionID : nil
      }
    for suspensionID in releasableSuspensions {
      recordPanelShortcutRecordingCommitKeyCodes.removeValue(
        forKey: suspensionID
      )
      recordPanelShortcutRecordingSuspensions.remove(suspensionID)
    }
  }
}

extension HotkeyEventTap {
  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      let recovery = withLock { () -> (Event?, CFMachPort?) in
        return (
          prepareRecognizersForEventTapRecovery(),
          eventTap
        )
      }
      // A release can be lost while the tap is disabled. First publish a
      // recoverable release for a latched gesture; if re-enabling fails,
      // teardown publishes globalInputUnavailable so pending, hold, and
      // toggle recordings all fail closed without a future key-up event.
      if let releaseEvent = recovery.0 {
        emit(releaseEvent)
      }
      if let tap = recovery.1 {
        if eventTapHealthChecker.ensureAvailable(tap) {
          withLock {
            guard eventTap === tap else { return }
            completeRecognizersForEventTapRecovery()
          }
        } else {
          requestEventTapTeardown(expectedTap: tap)
        }
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type == .scrollWheel {
      withLock {
        guard !(draftEditorActive && pushToTalkRecognizer.activeGesture == nil) else { return }
        doubleCommandTapRecognizer.reset()
      }
      return Unmanaged.passUnretained(event)
    }

    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    let outcome = withLock { () -> (first: Event?, second: Event?, swallow: Bool) in
      if draftEditorActive && pushToTalkRecognizer.activeGesture == nil {
        return (nil, nil, false)
      }
      if handleRecordPanelShortcutRecordingCommitKeyLocked(type: type, keyCode: keyCode) {
        return (nil, nil, true)
      }
      var firstEvent: Event?
      if isRecordPanelShortcutRouteEnabled, recordPanelHotkeyBinding == .doubleCommand {
        if doubleCommandTapRecognizer.handle(
          type: type,
          keyCode: keyCode,
          flags: flags,
          at: monotonicClock.now
        ) {
          firstEvent = .recordPanelRequested
        }
      } else {
        doubleCommandTapRecognizer.reset()
      }

      switch liveAudioEscapeRecognizer.handle(type: type, keyCode: keyCode, flags: flags) {
      case .passThrough:
        break
      case .swallow(let runID):
        return (firstEvent, runID.map { .liveAudioCancellationRequested($0) }, true)
      }

      let pushToTalkHandling: PushToTalkGestureRecognizerOutput
      if draftEditorActive || !recordPanelShortcutRecordingSuspensions.isEmpty,
        pushToTalkRecognizer.activeGesture == nil
      {
        // The app-local recorder must receive ordinary key events so
        // it can reject reserved voice chords with its normal feedback.
        // Only an already-latched voice gesture may continue through
        // this gate, because its release is required to stop capture.
        pushToTalkHandling = .passThrough
      } else {
        pushToTalkHandling = pushToTalkRecognizer.handle(type: type, keyCode: keyCode, flags: flags)
      }
      switch pushToTalkHandling {
      case .passThrough:
        break
      case .swallow(let emittedEvent):
        return (firstEvent, emittedEvent, true)
      }

      if let screenshotBinding, !draftEditorActive, recordPanelShortcutRecordingSuspensions.isEmpty,
        screenshotBinding != bufferOutputBinding, screenshotBinding != recordPanelHotkeyBinding
      {
        if case .swallow(let shouldEmit) = screenshotRecognizer.handle(
          type: type, keyCode: keyCode, flags: flags, binding: screenshotBinding)
        {
          return (firstEvent, shouldEmit ? .screenshotRequested : nil, true)
        }
      } else {
        screenshotRecognizer.reset()
      }

      if !draftEditorActive, recordPanelShortcutRecordingSuspensions.isEmpty,
        bufferOutputBinding != recordPanelHotkeyBinding
      {
        if case .swallow(let shouldEmit) = bufferOutputRecognizer.handle(
          type: type, keyCode: keyCode, flags: flags, binding: bufferOutputBinding)
        {
          return (firstEvent, shouldEmit ? .recordBufferOutputRequested : nil, true)
        }
      } else {
        bufferOutputRecognizer.reset()
      }

      if isRecordPanelShortcutRouteEnabled {
        if case .swallow(let shouldEmit) = recordPanelShortcutRecognizer.handle(
          type: type, keyCode: keyCode, flags: flags, binding: recordPanelHotkeyBinding)
        {
          return (firstEvent, shouldEmit ? .recordPanelRequested : nil, true)
        }
      } else {
        recordPanelShortcutRecognizer.reset()
      }

      return (firstEvent, nil, false)
    }

    if let first = outcome.first { emit(first) }
    if let second = outcome.second { emit(second) }
    return outcome.swallow ? nil : Unmanaged.passUnretained(event)
  }

  private func handleLiveAudioEscape(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> LiveAudioEscapeRecognizerOutput {
    withLock {
      liveAudioEscapeRecognizer.handle(type: type, keyCode: keyCode, flags: flags)
    }
  }

  private func handleDoubleCommandPanelShortcut(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags,
    at instant: ContinuousClock.Instant
  ) -> Bool {
    withLock {
      guard isRecordPanelShortcutRouteEnabled,
        recordPanelHotkeyBinding == .doubleCommand
      else {
        doubleCommandTapRecognizer.reset()
        return false
      }
      return doubleCommandTapRecognizer.handle(
        type: type,
        keyCode: keyCode,
        flags: flags,
        at: instant
      )
    }
  }

  private func handlePushToTalk(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> PushToTalkGestureRecognizerOutput {
    withLock {
      if draftEditorActive || !recordPanelShortcutRecordingSuspensions.isEmpty,
        pushToTalkRecognizer.activeGesture == nil
      {
        // The app-local recorder must receive ordinary key events so
        // it can reject reserved voice chords with its normal feedback.
        // Only an already-latched voice gesture may continue through
        // this gate, because its release is required to stop capture.
        return .passThrough
      }
      return pushToTalkRecognizer.handle(type: type, keyCode: keyCode, flags: flags)
    }
  }

  private func handleRecordPanelShortcut(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> RecordPanelShortcutRecognizerOutput {
    withLock {
      guard isRecordPanelShortcutRouteEnabled else {
        recordPanelShortcutRecognizer.reset()
        return .passThrough
      }
      return recordPanelShortcutRecognizer.handle(
        type: type,
        keyCode: keyCode,
        flags: flags,
        binding: recordPanelHotkeyBinding
      )
    }
  }

  private func handleRecordPanelShortcutRecordingCommitKey(
    type: CGEventType,
    keyCode: CGKeyCode
  ) -> Bool {
    withLock {
      handleRecordPanelShortcutRecordingCommitKeyLocked(type: type, keyCode: keyCode)
    }
  }

  private func handleRecordPanelShortcutRecordingCommitKeyLocked(
    type: CGEventType,
    keyCode: CGKeyCode
  ) -> Bool {
    guard type == .keyDown || type == .keyUp else { return false }
    let matchingSuspensions =
      recordPanelShortcutRecordingCommitKeyCodes
      .compactMap { suspensionID, commitKeyCode in
        commitKeyCode == keyCode ? suspensionID : nil
      }
    guard !matchingSuspensions.isEmpty else { return false }

    if type == .keyUp {
      for suspensionID in matchingSuspensions {
        recordPanelShortcutRecordingCommitKeyCodes.removeValue(
          forKey: suspensionID
        )
        recordPanelShortcutRecordingSuspensions.remove(suspensionID)
      }
      recordPanelShortcutRecognizer.reset()
      doubleCommandTapRecognizer.reset()
    }
    return true
  }

  private func emit(_ event: Event) {
    let activeContinuations = withLock {
      Array(continuations.values)
    }
    for continuation in activeContinuations {
      continuation.yield(event)
    }
  }

  private func removeContinuation(_ id: UUID) {
    withLock {
      continuations.removeValue(forKey: id)
    }
  }

  func testingHandle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    handle(type: type, event: event)
  }

  func testingIsRecordPanelShortcutEnabled() -> Bool {
    withLock { isRecordPanelShortcutRouteEnabled }
  }

  func testingHandleDoubleCommandPanelShortcut(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags,
    at instant: ContinuousClock.Instant
  ) -> Bool {
    handleDoubleCommandPanelShortcut(
      type: type,
      keyCode: keyCode,
      flags: flags,
      at: instant
    )
  }

  func testingHandlePushToTalk(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> PushToTalkGestureRecognizerOutput {
    handlePushToTalk(type: type, keyCode: keyCode, flags: flags)
  }

  func testingHandleLiveAudioEscape(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> LiveAudioEscapeRecognizerOutput {
    handleLiveAudioEscape(type: type, keyCode: keyCode, flags: flags)
  }

  func testingHandleRecordPanelShortcut(
    type: CGEventType,
    keyCode: CGKeyCode,
    flags: CGEventFlags
  ) -> RecordPanelShortcutRecognizerOutput {
    handleRecordPanelShortcut(type: type, keyCode: keyCode, flags: flags)
  }

  func testingHandleRecordPanelShortcutRecordingCommitKey(
    type: CGEventType,
    keyCode: CGKeyCode
  ) -> Bool {
    handleRecordPanelShortcutRecordingCommitKey(type: type, keyCode: keyCode)
  }

  func testingEmit(_ event: Event) {
    emit(event)
  }

  func testingInterruptPushToTalk(
    preservingActiveTrigger: Bool
  ) -> Event? {
    withLock {
      pushToTalkRecognizer.interrupt(
        preservingActiveTrigger: preservingActiveTrigger
      )
    }
  }

  func testingResetRecognizersForEventTapTeardown() -> Event {
    withLock {
      resetRecognizersForEventTapTeardown()
    }
    return .globalInputUnavailable
  }

  func testingPrepareRecognizersForEventTapRecovery() -> Event? {
    withLock {
      prepareRecognizersForEventTapRecovery()
    }
  }

  func testingCompleteRecognizersForEventTapRecovery() {
    withLock {
      completeRecognizersForEventTapRecovery()
    }
  }

  @discardableResult
  private func withLock<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  private var isRecordPanelShortcutRouteEnabled: Bool {
    recordPanelShortcutEnabled && !draftEditorActive && recordPanelShortcutRecordingSuspensions.isEmpty
  }
}
