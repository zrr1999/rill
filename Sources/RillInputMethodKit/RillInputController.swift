import AppKit
import CRime
import Carbon
import InputMethodKit
import RillInputMethodContracts
import RillInputMethodIPC

@MainActor
@objc(RillInputController)
public final class RillInputController: IMKInputController {
  public static var engine: RimeEngine?
  public static var learning: InputMethodLearningClient?
  private var session: RimeSession?
  private var inputClient: (any IMKTextInput)?
  private let candidates = CandidateWindow()
  private let composition = InputMethodComposition()

  public override func activateServer(_ sender: Any!) {
    nonisolated(unsafe) let owner = self
    nonisolated(unsafe) let sender = sender
    MainActor.assumeIsolated { owner.activate(sender) }
  }

  private func activate(_ sender: Any!) {
    guard let engine = Self.engine else { return }
    candidates.hide()
    if let session { rill_rime_clear(session.id) }
    composition.reset()
    inputClient = sender as? any IMKTextInput
    session = RimeSession(engine: engine)
    InputMethodAppearanceObserver.shared.reload()
    candidates.selected = { [weak self] index in
      guard let self, let session = self.session, let client = self.inputClient else { return }
      if rill_rime_select(session.id, Int32(index)) != 0 { self.update(client) }
    }
  }

  public override func deactivateServer(_ sender: Any!) {
    nonisolated(unsafe) let owner = self
    nonisolated(unsafe) let sender = sender
    MainActor.assumeIsolated { owner.deactivate(sender) }
  }

  private func deactivate(_ sender: Any!) {
    let departing = session
    if composition.hasMarkedText || candidates.isVisible {
      commit(sender)
      guard session === departing else { return }
    }
    candidates.hide()
    inputClient = nil
    session = nil
    composition.reset()
  }

  public override func recognizedEvents(_ sender: Any!) -> Int {
    Int(
      NSEvent.EventTypeMask([
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
      ]).rawValue)
  }

  public override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    nonisolated(unsafe) let owner = self
    nonisolated(unsafe) let sender = sender
    nonisolated(unsafe) let event = event
    return MainActor.assumeIsolated { owner.handleKey(event, client: sender) }
  }

  private func handleKey(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard let event, let client = sender as? any IMKTextInput, let session, session.id != 0 else {
      return false
    }
    if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
      if composition.hasMarkedText || candidates.isVisible {
        commit(sender)
      }
      return false
    }
    if let previous = inputClient, (previous as AnyObject) !== (client as AnyObject) {
      rill_rime_clear(session.id)
      composition.reset()
      candidates.hide()
    }
    inputClient = client
    if event.type == .keyDown, event.modifierFlags.contains(.command) {
      if composition.hasMarkedText || candidates.isVisible {
        commit(sender)
      }
      return false
    }
    guard let key = InputMethodKeyEvent(event) else { return false }
    let handled = rill_rime_process_key(session.id, key.key, key.modifiers) != 0
    if !handled && !composition.hasMarkedText && !candidates.isVisible {
      return false
    }
    update(client)
    return handled
  }

  public override func commitComposition(_ sender: Any!) {
    nonisolated(unsafe) let owner = self
    nonisolated(unsafe) let sender = sender
    MainActor.assumeIsolated { owner.commit(sender) }
  }

  private func commit(_ sender: Any!) {
    guard let session, let client = inputClient else { return }
    rill_rime_commit_composition(session.id)
    update(client, finishing: true)
  }

  private func update(_ client: any IMKTextInput, finishing: Bool = false) {
    guard let session else { return }
    let committed = session.takeCommit()
    let snapshot = session.snapshot()
    let isCurrent = composition.update(
      commit: committed, preedit: snapshot?.preedit ?? "", caret: snapshot?.caretUTF16 ?? 0,
      insert: { text in
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        if let learning = Self.learning, learning.hasActivePolicy,
          !IsSecureEventInputEnabled(), let bundle = client.bundleIdentifier()
        {
          learning.committed(text, application: bundle)
        }
      },
      mark: { text, selection in
        client.setMarkedText(
          text, selectionRange: selection,
          replacementRange: NSRange(location: NSNotFound, length: 0))
      })
    guard isCurrent else { return }
    if finishing { rill_rime_clear(session.id) }
    guard !finishing, let snapshot else {
      candidates.hide()
      return
    }
    candidates.show(
      snapshot, at: caretRect(in: client),
      fallbackCaret: {
        let marked = client.markedRange()
        let index = marked.location != NSNotFound ? marked.location : client.selectedRange().location
        guard index != NSNotFound else { return .zero }
        return client.firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
      }, pointerLocation: NSEvent.mouseLocation,
      appearance: InputMethodAppearanceObserver.shared.appearance)
  }

  private func caretRect(in client: any IMKTextInput) -> NSRect {
    var caret = NSRect.zero
    // IMK uses an offset relative to the inline session.
    _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &caret)
    return caret
  }
}

@MainActor
public final class InputMethodLearningClient {
  private let channel: LocalInputMethodChannel
  private var policy: InputMethodLearningPolicy?
  private var heartbeat: Timer?

  public init() throws {
    channel = try LocalInputMethodChannel(host: false)
    channel.receive = { [weak self] message, sender in
      guard let self, sender == LocalInputMethodChannel.hostPath else { return }
      switch message.payload {
      case .policy(let policy): self.policy = policy
      case .quitIfIdle(let expires):
        // Never defer a quit request across a composition or an unavailable host.
        guard expires > Date(), RillInputController.engine?.activeSessions == 0, Self.isSwitchedAway else { return }
        NSApplication.shared.terminate(nil)
      case .hello, .commit: break
      }
    }
    channel.didConnect = { [weak self] _ in self?.hello() }
    channel.didDisconnect = { [weak self] _ in self?.policy = nil }
    let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.hello() }
    }
    timer.tolerance = 0.5
    heartbeat = timer
    hello()
  }

  var hasActivePolicy: Bool {
    guard let policy, !policy.applications.isEmpty else { return false }
    return Date() < policy.expiresAt
  }

  private static var isSwitchedAway: Bool {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
    func value(_ key: CFString) -> String? {
      guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
      return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? String
    }
    return InputMethodUpdate.isSwitchedAway(
      sourceID: value(kTISPropertyInputSourceID), bundleID: value(kTISPropertyBundleID))
  }

  private func hello() {
    if !channel.send(InputMethodMessage(.hello), to: LocalInputMethodChannel.hostPath) {
      policy = nil
    }
  }

  public func committed(_ text: String, application: String) {
    guard let policy, policy.permits(application), text.utf8.count <= 2_048 else { return }
    let commit = InputMethodCommit(
      policyRevision: policy.revision, application: application, text: text)
    if !channel.send(InputMethodMessage(.commit(commit)), to: LocalInputMethodChannel.hostPath) {
      self.policy = nil
    }
  }

  public func shutdown() {
    heartbeat?.invalidate()
    heartbeat = nil
    policy = nil
    channel.shutdown()
  }
}
