import AppKit
import RillUI
import RillPlatform
import SwiftUI

@main
private enum RillEntryPoint {
  @MainActor static func main() {
    let arguments = CommandLine.arguments
    if arguments.dropFirst().first == "--validate-workflows" {
      guard arguments.count == 3 else { exit(2) }
      do {
        _ = try BuiltinWorkflowCatalog(directory: URL(fileURLWithPath: arguments[2])).manifest()
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("Invalid workflow resources: \(error.localizedDescription)\n".utf8))
        exit(1)
      }
    }
    if arguments.contains("--smoke-launch") {
      guard Bundle.main.object(forInfoDictionaryKey: "RillBuildKind") as? String == "preflight",
        arguments.count == 3, arguments[1] == "--smoke-launch",
        let phase = LaunchSmoke(rawValue: arguments[2])
      else { exit(2) }
      do {
        try phase.run()
      } catch {
        FileHandle.standardError.write(Data("Cannot initialize isolated launch storage.\n".utf8))
        exit(1)
      }
    }
    RillApplication.main()
  }
}

struct RillApplication: App {
  private static let mainWindowID = "main"

  static func setMainWindowOpen(_ isOpen: Bool) {
    let policy: NSApplication.ActivationPolicy = isOpen ? .regular : .accessory
    if NSApp.activationPolicy() != policy, !NSApp.setActivationPolicy(policy) {
      NSLog("Rill could not change its activation policy to %@", String(describing: policy))
    }
  }

  static func openMainWindow(_ openWindow: OpenWindowAction) {
    // AppKit must see a regular app when it hands over the menu bar.
    setMainWindowOpen(true)
    NSApp.activate()
    openWindow(id: mainWindowID)
  }

  @NSApplicationDelegateAdaptor(VoiceInputApplicationDelegate.self)
  private var applicationDelegate
  private let updater = AppUpdater()
  @State private var container: AppContainer
  private let recordPanelController: RecordPanelController
  private let liveSubtitlePanelController: LiveSubtitlePanelController

  @MainActor
  init() {
    let container = AppBootstrap.makeContainer()
    let recordPanelController: RecordPanelController = RecordPanelController()
    let liveSubtitlePanelController = LiveSubtitlePanelController()

    recordPanelController.configureDrafts(
      model: container.model, output: container.bufferOutput,
      editingActivity: container.setDraftEditorActive)
    let showPanel: (RecordPanelPresentation.Mode?, Bool) -> Void = {
      [
        weak recordPanelController, weak model = container.model,
        delivery = container.systemClipboardCaptureController.recordDelivery
      ] mode, toggle in
      guard let recordPanelController, let model else { return }
      recordPanelController.show(
        model: model, mode: mode, toggle: toggle,
        deliverSelection: { subject, target in
          await delivery.reuseRecord(
            subject,
            to: target
          )
        },
        copySelection: { subject in
          await delivery.reuseRecord(
            subject, copyOnly: true)
        },
        onDeliveryAbort: {
          await delivery.reportSelectedRecordDeliveryUnavailable()
        }
      )
    }
    container.model.launcher.showPanel = { [weak recordPanelController, weak model = container.model] in
      guard let model, !model.isApplicationShuttingDown else { return }
      recordPanelController?.showLauncher(model: model)
    }
    container.model.installRecordPanelAction { showPanel(nil, true) }
    container.model.recordWorkspace.buffers.openEditorAction = { showPanel(.drafts, false) }
    container.model.voice.installLiveSubtitlePanelAction {
      [liveSubtitlePanelController] snapshot, language in
      liveSubtitlePanelController.update(snapshot: snapshot, language: language)
    }
    container.model.voice.installLiveAudioCancellationAction(
      container.setLiveAudioEscapeCancellationRunID
    )
    liveSubtitlePanelController.installRemoveDurationLimitAction(
      container.removeLiveAudioDurationLimit
    )

    self._container = State(initialValue: container)
    self.recordPanelController = recordPanelController
    self.liveSubtitlePanelController = liveSubtitlePanelController
    RillIntentBridge.install(
      model: container.model,
      recording: container.recordingSessionManager
    )
    let shutdown = container.shutdown
    applicationDelegate.installEscapeAction {
      container.model.voice.stopSpeechPlaybackIfActive()
    }
    applicationDelegate.installCleanupOperation {
      await recordPanelController.shutdown()
      await shutdown()
    }
  }

  var body: some Scene {
    Window(container.model.localizedWindowTitle, id: Self.mainWindowID) {
      MainShellView(model: container.model, onWindowOpenChange: Self.setMainWindowOpen)
        .environment(updater?.settings)
        .environment(\.locale, container.model.settings.language.formattingLocale)
    }
    .defaultSize(width: 960, height: 720)
    .commands {
      RillGlobalSearchCommands(language: container.model.settings.language)
      RillSettingsCommands(model: container.model, updates: updater?.settings)
    }

    MenuBarExtra {
      MenuBarContent(model: container.model)
        .environment(updater?.settings)
        .environment(\.locale, container.model.settings.language.formattingLocale)
    } label: {
      Label {
        Text(container.model.localizedMenuBarTitle)
      } icon: {
        RillMenuBarIcon.image(for: menuBarSystemSymbol)
      }
      .labelStyle(.iconOnly)
    }
    .menuBarExtraStyle(.menu)
  }

  private var menuBarSystemSymbol: RillSystemSymbol {
    MenuBarSystemSymbolPolicy.symbol(
      isVoiceRunActive: container.model.voice.isRunning,
      globalInputCapability: container.model.globalInputCapability,
      systemClipboardCaptureEnabled: container.model.settings.systemClipboardCaptureEnabled,
      clipboardCaptureState: container.model.systemClipboardCaptureControlSnapshot.state,
      recordCount: container.model.recordCount
    )
  }
}

private struct MenuBarContent: View {
  @Environment(\.openWindow) private var openWindow

  let model: AppModel

  var body: some View {
    MenuBarStatusView(
      model: model,
      openMainWindow: { RillApplication.openMainWindow(openWindow) },
      openAbout: openAboutFromMenu,
      quitApplication: { NSApp.terminate(nil) }
    )
  }

  private func openAboutFromMenu() {
    NSApp.activate()
    NSApp.orderFrontStandardAboutPanel(nil)
  }

}

private struct RillSettingsCommands: Commands {
  @Environment(\.openWindow) private var openWindow
  let model: AppModel
  let updates: UpdateSettings?

  var body: some Commands {
    CommandGroup(replacing: .appSettings) {
      Button(L10n.text(.settingsMenuCommand, language: model.settings.language)) {
        model.presentSettings()
        RillApplication.openMainWindow(openWindow)
      }
      .keyboardShortcut(",", modifiers: .command)

      CheckForUpdatesButton(updates: updates, language: model.settings.language)
        .disabled(model.isApplicationShuttingDown)
    }
  }
}
