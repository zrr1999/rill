import AppKit
import SwiftUI
import RillCore

enum VoiceSetupPermissionPane {
  case microphone, inputMonitoring, accessibility

  var title: L10n.InterfaceKey {
    switch self {
    case .microphone: .microphone
    case .inputMonitoring: .voiceSetupInputMonitoring
    case .accessibility:
      if #available(macOS 27.3, *) { .voiceSetupProtectionOverride } else if #available(macOS 27, *) { .voiceSetupDeviceControl } else { .accessibility }
    }
  }

  var acceptsAppDrag: Bool {
    switch self {
    case .microphone: false
    case .inputMonitoring: true
    case .accessibility:
      if #available(macOS 27.3, *) { false } else { true }
    }
  }
}

struct VoiceSetupPermissionInstructions: View {
  let pane: VoiceSetupPermissionPane
  let language: AppLanguage
  var applicationURL = Bundle.main.bundleURL

  var body: some View {
    VStack(alignment: .leading, spacing: RillSpacing.card) {
      if pane.acceptsAppDrag {
        HStack {
          Image(nsImage: NSWorkspace.shared.icon(forFile: applicationURL.path))
            .resizable().frame(width: 40, height: 40)
          Text(verbatim: applicationURL.lastPathComponent).font(.headline)
        }
        .onDrag { NSItemProvider(object: applicationURL as NSURL) }
        Button(L10n.text(.voiceSetupShowInFinder, language: language)) {
          NSWorkspace.shared.activateFileViewerSelecting([applicationURL])
        }
      }
      Text(L10n.text(pane.acceptsAppDrag ? .voiceSetupDragApp : .voiceSetupSelectApp, language: language))
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(RillSpacing.panel)
    .frame(width: 256, alignment: .leading)
  }
}

/// Keeps the user's instructions visible while System Settings owns keyboard focus.
@MainActor
final class VoiceSetupPermissionGuide {
  private var panel: NSPanel?
  private var pane: VoiceSetupPermissionPane?

  func prepare(_ pane: VoiceSetupPermissionPane, language: AppLanguage) {
    close()
    let content = NSHostingView(rootView: VoiceSetupPermissionInstructions(pane: pane, language: language))
    let panel = NSPanel(
      contentRect: NSRect(origin: .zero, size: content.fittingSize),
      styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.title = L10n.text(pane.title, language: language)
    panel.contentView = content
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    self.panel = panel
    self.pane = pane
  }

  func applicationActivated(_ app: NSRunningApplication) {
    guard let panel else { return }
    guard app.bundleIdentifier == "com.apple.systempreferences" else {
      if !panel.isVisible, app.activationPolicy == .accessory { return }
      close()
      return
    }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    let bounds =
      windows?.first {
        $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0
      }?[kCGWindowBounds as String] as? NSDictionary
    let screens = NSScreen.screens
    guard let primary = screens.first else { return }
    let settings = bounds.flatMap { CGRect(dictionaryRepresentation: $0) }.map {
      CGRect(x: $0.minX, y: primary.frame.maxY - $0.maxY, width: $0.width, height: $0.height)
    }
    let screen =
      settings.flatMap { rect in screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) } }
      ?? NSScreen.main ?? primary
    let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
    let anchor = settings ?? area
    let size = panel.frame.size
    let right = anchor.maxX + 8
    let x = right + size.width <= area.maxX ? right : max(area.minX, min(area.maxX - size.width, anchor.minX - 8 - size.width))
    panel.setFrameTopLeftPoint(NSPoint(x: x, y: min(area.maxY, max(area.minY + size.height, anchor.maxY))))
    panel.orderFrontRegardless()
  }

  func update(_ readiness: VoiceSetupReadiness) {
    switch pane {
    case .microphone where readiness.microphone == .granted,
      .accessibility where readiness.accessibility == .granted,
      .inputMonitoring where readiness.globalInput.isAvailable:
      close()
    default: break
    }
  }

  func close() {
    pane = nil
    panel?.close()
    panel = nil
  }
}
