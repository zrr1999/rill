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
  @Environment(\.openWindow) private var openWindow
  private let updater = AppUpdater()
  private var model: AppModel? { applicationDelegate.startup.value?.model }

  @MainActor
  init() {
    let delegate = applicationDelegate
    delegate.startup.start { [weak delegate] in
      guard let delegate, let persistence = AppPersistence.makeBackends() else { return nil }
      let container = AppBootstrap.makeContainer(persistence: persistence)
      delegate.install(container)
      return container
    }
  }

  var body: some Scene {
    Window(model?.localizedWindowTitle ?? "Rill", id: Self.mainWindowID) {
      if let model {
        MainShellView(model: model, onWindowOpenChange: Self.setMainWindowOpen)
          .environment(updater?.settings)
          .environment(\.locale, model.settings.language.formattingLocale)
      } else {
        LocalStorageWaitingView()
          .onDisappear {
            if model == nil { Self.setMainWindowOpen(false) }
          }
      }
    }
    .defaultSize(width: 960, height: 720)
    .commands {
      if let model {
        RillGlobalSearchCommands(language: model.settings.language)
        RillSettingsCommands(model: model, updates: updater?.settings)
      }
    }

    MenuBarExtra {
      if let model {
        MenuBarContent(model: model)
          .environment(updater?.settings)
          .environment(\.locale, model.settings.language.formattingLocale)
      } else {
        Text(LocalStorageWaitingView.title(language: .preferred))
        Button(L10n.string(.menuOpenMainWindow, language: .preferred)) {
          Self.openMainWindow(openWindow)
        }
        Divider()
        Button(L10n.string(.menuQuit, language: .preferred)) { NSApp.terminate(nil) }
          .keyboardShortcut("q", modifiers: .command)
      }
    } label: {
      Label {
        Text(model?.localizedMenuBarTitle ?? "Rill")
      } icon: {
        RillMenuBarIcon.image(for: menuBarSystemSymbol)
      }
      .labelStyle(.iconOnly)
    }
    .menuBarExtraStyle(.menu)
  }

  private var menuBarSystemSymbol: RillSystemSymbol {
    guard let model else { return .lockFill }
    return MenuBarSystemSymbolPolicy.symbol(
      isVoiceRunActive: model.voice.isRunning,
      globalInputCapability: model.globalInputCapability,
      systemClipboardCaptureEnabled: model.settings.systemClipboardCaptureEnabled,
      clipboardCaptureState: model.systemClipboardCaptureControlSnapshot.state,
      recordCount: model.hasRecords ? 1 : 0
    )
  }
}

private extension VoiceInputApplicationDelegate {
  func install(_ container: AppContainer) {
    let recordPanelController = RecordPanelController()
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

    RillIntentBridge.install(
      model: container.model,
      recording: container.recordingSessionManager
    )
    let shutdown = container.shutdown
    installEscapeAction {
      container.model.voice.stopSpeechPlaybackIfActive()
    }
    installCleanupOperation {
      await recordPanelController.shutdown()
      await shutdown()
    }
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
