import AppKit
import RillCore
import RillPersistence
import RillPlatform
import RillUI

/// Runs the packaged app's model and shutdown pipeline without starting desktop integrations.
enum LaunchSmoke: String {
  case fresh, change, restore

  @MainActor
  func run() throws -> Never {
    let directory = URL.currentDirectory().appending(path: "RillLaunchSmoke", directoryHint: .isDirectory)
    let key = FileHandle.standardInput.readData(ofLength: AESGCMDataProtector.keyByteCount + 1)
    let store = try SQLitePersistenceStore(
      databaseURL: directory.appending(path: "smoke.sqlite"),
      localDataProtector: AESGCMDataProtector(key: key))
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let container = Self.isolatedContainer(store: store, directory: directory)
    let delegate = VoiceInputApplicationDelegate()
    app.delegate = delegate
    delegate.installCleanupOperation {
      await container.shutdown()
      FileHandle.standardOutput.write(Data("smoke: shutdown complete\n".utf8))
    }
    let observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didFinishLaunchingNotification, object: app, queue: .main
    ) { _ in
      Task { @MainActor in
        let model = container.model
        await model.waitForInitialVoiceConfiguration()
        guard !model.workflowLibrary.builtInWorkflows.isEmpty else { fail("missing built-in workflows") }
        guard !model.settings.isLoading, model.settings.canMutateScalarSettings(in: .interface) else {
          fail("interface settings unavailable")
        }
        guard model.settings.language == (self == .restore ? .simplifiedChinese : .english) else {
          fail("unexpected interface language")
        }
        if self == .change, !model.setInterfaceLanguage(.simplifiedChinese) {
          fail("language change rejected")
        }
        FileHandle.standardOutput.write(Data("smoke: \(self.rawValue) ready\n".utf8))
        // Return from this main-actor task before AppKit enters its nested termination loop.
        // The delegate needs the main queue to drain the pending write and reply.
        RunLoop.main.perform(inModes: [.default]) {
          MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
      }
    }
    withExtendedLifetime((delegate, observer)) { app.run() }
    exit(1)
  }

  @MainActor
  static func isolatedContainer(store: SQLitePersistenceStore, directory: URL) -> AppContainer {
    let persistence = PersistenceBackends(
      localPersistenceStatus: .ready, diagnosticRepository: store, historyRepository: store,
      runHistoryBrowser: store, runReceiptRepository: store, settingsStore: store,
      clipboardVault: store,
      recordGraphPersistenceStore: store, residuePurger: nil,
      temporaryFileCleanupService: RillTemporaryFileCleanupService(
        janitor: RillTemporaryFileJanitor(temporaryDirectory: directory)),
      failedAudioRecoveryStore: nil, corpusRecordingArchiveStore: nil, startupDiagnostic: nil)
    return AppBootstrap.makeContainer(persistence: persistence, isolated: true)
  }

  private func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("smoke: \(reason)\n".utf8))
    exit(1)
  }
}
