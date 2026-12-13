import AppKit
import ApplicationServices
import Carbon
import RillCore

@MainActor
public final class FocusTracker: NSObject, @unchecked Sendable {
  private var applicationActivationRevision: UInt64 = 0

  struct Selection: Sendable {
    let role: String?
    let text: String
  }

  private let identity: @MainActor () -> FocusSnapshot
  private let readSelection: @Sendable (Int32) async -> Selection?
  private let queryBudget: Duration
  private let queries = BoundedOperation()

  public override convenience init() {
    self.init(identity: FocusTracker.frontmostApplication, readSelection: FocusTracker.selectedText)
  }

  init(
    identity: @escaping @MainActor () -> FocusSnapshot,
    queryBudget: Duration = .milliseconds(200),
    readSelection: @escaping @Sendable (Int32) async -> Selection?
  ) {
    self.identity = identity
    self.readSelection = readSelection
    self.queryBudget = queryBudget
    super.init()
    NSWorkspace.shared.notificationCenter.addObserver(
      self,
      selector: #selector(applicationDidActivate(_:)),
      name: NSWorkspace.didActivateApplicationNotification,
      object: nil
    )
  }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }

  public func captureCurrent() async -> FocusSnapshot {
    let sample = capturePrivacyIdentitySample()
    return await captureCurrent(ifFocusMatches: sample) ?? capturePrivacyIdentity()
  }

  func captureCurrent(ifFocusMatches expected: FocusPrivacyIdentitySample) async -> FocusSnapshot? {
    let sample = capturePrivacyIdentitySample()
    guard sample.hasSamePrivacyIdentity(as: expected), !Task.isCancelled else { return nil }
    var focus = sample.focus
    guard let pid = focus.processIdentifier, !focus.secureInput else { return focus }
    let selection = try? await queries.run(timeout: queryBudget) { [readSelection] in
      await readSelection(pid)
    }
    guard !Task.isCancelled, capturePrivacyIdentitySample().hasSamePrivacyIdentity(as: sample) else {
      return nil
    }
    focus.focusedRole = selection?.role
    focus.selectedText = selection?.text ?? ""
    return focus
  }

  // Limit individual messages on these elements only. A stalled AX server
  // must not block the main actor or change the global accessibility timeout.
  @concurrent nonisolated private static func selectedText(pid: Int32) async -> Selection? {
    let app = AXUIElementCreateApplication(pid)
    guard AXUIElementSetMessagingTimeout(app, 0.04) == .success,
      let element = focusedElement(in: app),
      AXUIElementSetMessagingTimeout(element, 0.04) == .success
    else { return nil }
    var owner: pid_t = 0
    guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
    let role = copyStringAttribute(kAXRoleAttribute as CFString, from: element)
    guard !Task.isCancelled, !IsSecureEventInputEnabled() else { return nil }
    let text = copyStringAttribute(kAXSelectedTextAttribute as CFString, from: element) ?? ""
    guard !Task.isCancelled, !IsSecureEventInputEnabled(),
      let current = focusedElement(in: app), CFEqual(element, current)
    else { return nil }
    return Selection(role: role, text: text)
  }

  nonisolated private static func focusedElement(in app: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
  }

  public func capturePrivacyIdentity() -> FocusSnapshot {
    identity()
  }

  private static func frontmostApplication() -> FocusSnapshot {
    let app = NSWorkspace.shared.frontmostApplication
    return FocusSnapshot(
      applicationName: app?.localizedName,
      bundleIdentifier: app?.bundleIdentifier,
      processIdentifier: app?.processIdentifier,
      focusedRole: nil,
      selectedText: "",
      secureInput: IsSecureEventInputEnabled()
    )
  }

  public func capturePrivacyIdentitySample() -> FocusPrivacyIdentitySample {
    FocusPrivacyIdentitySample(
      focus: capturePrivacyIdentity(),
      applicationActivationRevision: applicationActivationRevision
    )
  }

  @objc
  private func applicationDidActivate(_ notification: Notification) {
    applicationActivationRevision &+= 1
  }

  nonisolated private static func copyStringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
      return nil
    }
    return value as? String
  }
}
