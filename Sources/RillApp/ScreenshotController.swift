import AppKit
import Carbon
import ImageIO
import RillCore
import RillPlatform
import RillUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ScreenshotController: NSObject, NSWindowDelegate {
  private let privacy: PrivacyPolicySettingsSource
  private let pasteboard: SystemClipboardPort
  private var panel: ScreenshotPanel?
  private var savePanel: NSSavePanel?
  private var webSelection = ScreenshotView.WebSelection.hidden
  private var webPID: pid_t?
  private var operation: Task<Void, Never>?
  private var watch: Task<Void, Never>?
  private var language = AppLanguage.english
  private var screen: NSScreen?
  private var stopped = false
  private(set) var session: ScreenshotSession?

  init(privacy: PrivacyPolicySettingsSource, pasteboard: SystemClipboardPort) {
    self.privacy = privacy
    self.pasteboard = pasteboard
    super.init()
    let workspace = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.activeSpaceDidChangeNotification,
    ] {
      workspace.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: nil)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(interrupted(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(interrupted(_:)), name: .init("com.apple.screenIsLocked"), object: nil)
  }

  func toggle(language: AppLanguage) {
    guard !stopped else { return }
    guard session == nil else { return cancel() }
    self.language = language
    guard ScreenContextCapture.hasPermission || ScreenContextCapture.requestPermission() else {
      return failure(permission: true)
    }
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
      let displayID = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value,
      let policy = try? privacy.currentSnapshot(), !IsSecureEventInputEnabled()
    else { return failure() }

    self.screen = screen
    let session = ScreenshotSession(revision: policy.revision)
    self.session = session
    let excluded = Set(policy.settings.sensitiveAppRules.filter(\.enabled).map(\.normalizedBundleIdentifier))
    operation = Task {
      do {
        let image = try await DesktopScreenshotCapture().capture(displayID: displayID, excludingApplications: excluded)
        guard isCurrent(session) else { return }
        if let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
          bundle == "com.zrr1999.weft", !excluded.contains(SensitiveAppRule(bundleIdentifier: bundle).normalizedBundleIdentifier),
          WeftCaptureClient.isAvailable
        {
          webPID = app.processIdentifier
          webSelection = .offered
        }
        session.show(image)
        present(session)
      } catch {
        guard self.session === session else { return }
        cancel()
        failure(permission: !ScreenContextCapture.hasPermission)
      }
    }
    watch = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        guard self?.isCurrent(session) == true else { return }
      }
    }
  }

  private func isCurrent(_ candidate: ScreenshotSession) -> Bool {
    guard session === candidate else { return false }
    guard !stopped, !IsSecureEventInputEnabled(), ScreenContextCapture.hasPermission,
      (try? privacy.currentSnapshot().revision) == candidate.revision
    else {
      cancel()
      return false
    }
    return true
  }

  private func present(_ session: ScreenshotSession) {
    guard let screen, let image = session.image else { return }
    let window = panel ?? ScreenshotPanel(screen: screen)
    let command: (ScreenshotCommand) -> Void = { [weak self, weak session] action in
      guard let self, let session, self.isCurrent(session) else { return }
      self.handle(action, session: session)
    }
    window.command = command
    window.selecting = session.phase == .selecting
    window.canPickWeb = window.selecting && (webSelection == .offered || webSelection == .unavailable)
    window.delegate = self
    window.title = L10n.text(.screenshotTitle, language: language)
    let view = ScreenshotView(
      image: image, phase: session.phase, language: language, webSelection: webSelection, perform: command)
    window.contentView = NSHostingView(rootView: view)
    if panel == nil {
      panel = window
      window.setFrame(screen.frame, display: false)
      window.makeKeyAndOrderFront(nil)
    }
  }

  private func handle(_ action: ScreenshotCommand, session: ScreenshotSession) {
    guard webSelection != .connecting || action == .cancel else { return }
    switch action {
    case .selectWeb:
      pickWeb(session)
    case .cancel:
      cancel()
    case .retake:
      guard session.canExport else { return }
      cancel()
      toggle(language: language)
    case .select(let pixels):
      if session.select(pixels) { present(session) }
    case .entireScreen:
      if session.select(nil) { present(session) }
    case .copy:
      export(session, to: nil)
    case .save:
      guard session.canExport, let panel, savePanel == nil else { return }
      let save = NSSavePanel()
      save.allowedContentTypes = [.png]
      save.nameFieldStringValue = "Rill-\(Int(Date.now.timeIntervalSince1970)).png"
      savePanel = save
      save.beginSheetModal(for: panel) { [weak self, weak save] response in
        guard let self, let save, save === self.savePanel else { return }
        self.savePanel = nil
        guard self.isCurrent(session), response == .OK, let url = save.url else { return }
        self.export(session, to: url)
      }
    }
  }

  private func pickWeb(_ session: ScreenshotSession) {
    guard panel?.canPickWeb == true, let screen, let webPID else { return }
    guard let target = WeftScreenshotTarget.current(on: screen), target.pid == webPID else {
      webSelection = .unavailable
      return present(session)
    }
    webSelection = .connecting
    present(session)
    operation = Task {
      let result = await WeftScreenshotPicker.pick(target, using: WeftCaptureClient()) {
        guard self.isCurrent(session), self.panel?.isKeyWindow == true,
          WeftScreenshotTarget.current(on: screen) == target
        else { return false }
        self.dismissPanel()
        session.releaseDesktop()
        return true
      }
      guard isCurrent(session) else { return }
      switch result {
      case .keepDesktop:
        webSelection = .unavailable
        present(session)
      case .cancelled:
        cancel()
      case .preview(let image):
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == webPID,
          session.previewWebSelection(image)
        else { return cancel() }
        webSelection = .hidden
        present(session)
      }
    }
  }

  private func export(_ session: ScreenshotSession, to url: URL?) {
    guard savePanel == nil, let image = session.beginExport() else { return }
    let change = pasteboard.currentChangeCount()
    present(session)
    operation = Task {
      do {
        let png = try await ScreenshotSession.png(image)
        guard isCurrent(session) else { return }
        if let url {
          try await Self.write(png, to: url)
        } else {
          try await pasteboard.copyScreenshot(png, ifChangeCountIs: change)
        }
        if self.session === session { cancel() }
      } catch {
        guard isCurrent(session) else { return }
        session.retry()
        present(session)
      }
    }
  }

  @concurrent private static func write(_ data: Data, to url: URL) async throws {
    try Task.checkCancellation()
    try data.write(to: url, options: .atomic)
  }

  func windowDidResignKey(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, window === panel, savePanel == nil else { return }
    cancel()
  }

  @objc private func interrupted(_ notification: Notification) {
    cancel()
  }

  private func cancel() {
    session?.close()
    session = nil
    watch?.cancel()
    watch = nil
    operation?.cancel()
    operation = nil
    let save = savePanel
    savePanel = nil
    save?.cancel(nil)
    dismissPanel()
    webSelection = .hidden
    webPID = nil
    screen = nil
  }

  private func dismissPanel() {
    panel?.delegate = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
  }

  func shutdown() async {
    stopped = true
    let pending = operation
    cancel()
    await pending?.value
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
  }

  private func failure(permission: Bool = false) {
    let alert = NSAlert()
    alert.messageText = L10n.text(.screenshotTitle, language: language)
    alert.informativeText = L10n.text(permission ? .screenshotPermission : .screenshotFailed, language: language)
    if permission {
      alert.addButton(withTitle: L10n.text(.screenshotOpen, language: language))
      alert.addButton(withTitle: L10n.text(.screenshotCancel, language: language))
    }
    if alert.runModal() == .alertFirstButtonReturn, permission,
      let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    {
      NSWorkspace.shared.open(url)
    }
  }
}

@MainActor
final class ScreenshotSession {
  let revision: UInt64
  private(set) var phase = ScreenshotView.Phase.selecting
  private(set) var image: CGImage?
  private var closed = false

  init(revision: UInt64) {
    self.revision = revision
  }

  func show(_ image: CGImage) {
    guard !closed, self.image == nil else { return }
    self.image = image
  }

  func releaseDesktop() {
    guard phase == .selecting else { return }
    image = nil
  }

  func previewWebSelection(_ result: CGImage) -> Bool {
    guard !closed, phase == .selecting, image == nil else { return false }
    image = result
    phase = .preview
    return true
  }

  func select(_ pixels: CGRect?) -> Bool {
    guard phase == .selecting, let image else { return false }
    if let pixels {
      guard !pixels.isEmpty, CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(pixels),
        let crop = image.cropping(to: pixels)
      else { return false }
      self.image = crop
    }
    phase = .preview
    return true
  }

  var canExport: Bool { image != nil && (phase == .preview || phase == .retry) }

  func beginExport() -> CGImage? {
    guard canExport else { return nil }
    phase = .exporting
    return image
  }

  func retry() {
    guard !closed, phase == .exporting else { return }
    phase = .retry
  }

  func close() {
    closed = true
    image = nil
  }

  @concurrent static func png(_ image: CGImage) async throws -> Data {
    try Task.checkCancellation()
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    try Task.checkCancellation()
    return bytes as Data
  }
}

private final class ScreenshotPanel: NSPanel {
  var command: ((ScreenshotCommand) -> Void)?
  var selecting = false
  var canPickWeb = false
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  init(screen: NSScreen) {
    super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    level = .popUpMenu
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    hidesOnDeactivate = false
    hasShadow = false
    isFloatingPanel = true
  }

  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, attachedSheet == nil {
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      switch (event.keyCode, flags) {
      case (53, []): return command?(.cancel) ?? ()
      case (48, []) where canPickWeb:
        if !event.isARepeat { command?(.selectWeb) }
        return
      case (49, []) where selecting: return command?(.entireScreen) ?? ()
      case (36, []), (8, .command): return command?(.copy) ?? ()
      case (1, .command): return command?(.save) ?? ()
      default: break
      }
    }
    super.sendEvent(event)
  }
}
