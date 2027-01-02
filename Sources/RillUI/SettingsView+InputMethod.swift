import AppKit
import Carbon
import RillCore
import RillKnowledge
import SwiftUI

struct InputMethodUpdateButton: View {
  let model: AppModel
  let open: () -> Void

  var body: some View {
    if model.inputMethod?.hasComponentUpdate == true && !model.isApplicationShuttingDown {
      Button(action: open) {
        Label(L10n.inputMethod(.updateNotice, language: model.settings.language), systemImage: RillSystemSymbol.arrowClockwiseCircle.rawValue)
      }
      .accessibilityIdentifier("input-method-update-notice")
    }
  }
}

struct InputMethodUpdatePrompt: View {
  let input: InputMethodFeatureModel
  let language: AppLanguage
  let update: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: RillSpacing.panel) {
      Label(L10n.inputMethod(.updateNotice, language: language), systemImage: RillSystemSymbol.arrowClockwiseCircle.rawValue)
        .font(.title2.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      if case .updateAvailable(let installed, let bundled) = input.installationState {
        ForEach(L10n.inputMethodChanges(from: installed, through: bundled, language: language), id: \.self) { change in
          Label(change, systemImage: RillSystemSymbol.checkmarkCircle.rawValue)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Text(L10n.inputMethod(.updateHelp, language: language))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L10n.inputMethod(.updateLater, language: language)) {
          input.remindOnNextLaunch()
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("input-method-update-later")
        Button(L10n.inputMethod(.update, language: language), action: update)
          .keyboardShortcut(.defaultAction)
          .accessibilityIdentifier("input-method-update-now")
      }
    }
    .padding(RillSpacing.section)
    .frame(width: 424)
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityIdentifier("input-method-update-prompt")
  }
}

struct InputMethodUpdateProgress: View {
  let input: InputMethodFeatureModel
  let language: AppLanguage

  var body: some View {
    HStack(spacing: RillSpacing.row) {
      if let phase = input.updatePhase {
        ProgressView().controlSize(.small)
        Text(L10n.inputMethodProgress(phase, language: language))
        Spacer()
        if phase != .replacing {
          Button(L10n.recordText(.cancel, language: language)) { input.cancelUpdate() }
            .accessibilityIdentifier("input-method-update-cancel")
        }
      } else if let status = input.status {
        Text(status.string(for: language))
        Spacer()
        Button(L10n.workspace(.done, language: language)) { input.showsUpdateCompletion = false }
      }
    }
    .padding(RillSpacing.dense)
    .background(.bar)
    .accessibilityIdentifier("input-method-update-progress")
  }
}

@MainActor
private enum ApplicationDisplayNameCache {
  private static var cache: [String: String] = [:]

  static func name(for identifier: String) -> String {
    if let cached = cache[identifier] { return cached }
    let resolved =
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)?.deletingPathExtension()
      .lastPathComponent ?? identifier
    if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
    cache[identifier] = resolved
    return resolved
  }
}

struct InputMethodSettingsView: View {
  @Bindable var input: InputMethodFeatureModel
  var language: AppLanguage
  let keyboardFocus: FocusState<SettingsSection?>.Binding
  let accessibilityFocus: AccessibilityFocusState<SettingsSection?>.Binding

  private func applicationName(_ identifier: String) -> String {
    ApplicationDisplayNameCache.name(for: identifier)
  }

  var body: some View {
    Section(L10n.inputMethod(.sectionTitle, language: language)) {
      Text(L10n.inputMethod(.description, language: language))
        .font(.caption).foregroundStyle(.secondary)
      Text(L10n.inputMethodState(input.installationState, language: language))
        .accessibilityIdentifier("input-method-installation-state")
      Button(L10n.inputMethod(input.installationAction, language: language)) {
        Task { await input.installInputMethod() }
      }
      .disabled(input.isInstalling)
      .focused(keyboardFocus, equals: .inputMethod)
      .accessibilityFocused(accessibilityFocus, equals: .inputMethod)
      .accessibilityIdentifier("input-method-install")
      if input.installationState == .notInstalled {
        Button(L10n.inputMethod(.importProfile, language: language)) {
          let panel = NSOpenPanel()
          panel.canChooseDirectories = true
          panel.canChooseFiles = false
          panel.allowsMultipleSelection = false
          panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
              "Library/Rime")
          panel.message = L10n.inputMethod(.importPanel, language: language)
          if panel.runModal() == .OK, let url = panel.url {
            Task { await input.installInputMethod(importing: url) }
          }
        }.disabled(input.isInstalling)
        Text(L10n.inputMethod(.importNotice, language: language))
          .font(.caption).foregroundStyle(.secondary)
      }
      if input.installationState == .registered || input.installationState == .registrationPending {
        Text(L10n.inputMethod(.activationHelp, language: language))
          .font(.caption).foregroundStyle(.secondary)
      }
      if let status = input.status { Text(status.string(for: language)).font(.caption) }
      if let error = input.error { Text(error.string(for: language)).foregroundStyle(.red).font(.caption) }
      Button(L10n.inputMethod(.openSettings, language: language)) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
          NSWorkspace.shared.open(url)
        }
      }
      InputMethodAppearanceSettingsView(model: input.appearance, language: language)
      Toggle(
        L10n.inputMethod(.learnFromTyping, language: language),
        isOn: Binding(get: { input.state.enabled }, set: { input.setEnabled($0) })
      )
      .disabled(!input.isReady)
      Text(L10n.inputMethod(.learnNotice, language: language))
        .font(.caption).foregroundStyle(.secondary)
      Button(L10n.inputMethod(.chooseApps, language: language)) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK {
          for url in panel.urls {
            if let identifier = Bundle(url: url)?.bundleIdentifier {
              input.setApplication(identifier, allowed: true)
            }
          }
        }
      }.disabled(!input.isReady)
      if !input.state.allowedApplications.isEmpty {
        LazyVStack(spacing: RillSpacing.dense) {
          ForEach(input.state.allowedApplications.sorted(), id: \.self) { app in
            HStack {
              Text(applicationName(app))
              Spacer()
              Button(L10n.inputMethod(.remove, language: language)) { input.setApplication(app, allowed: false) }
            }
          }
        }
      }
      let suggestions = input.visibleSuggestions
      if let lastID = suggestions.last?.id {
        // A grouped Form lays out every direct row when opening settings, even below the fold.
        LazyVStack(spacing: RillSpacing.dense) {
          ForEach(suggestions) { suggestion in
            VStack(spacing: RillSpacing.dense) {
              suggestionRow(suggestion)
              if suggestion.id != lastID { Divider() }
            }
          }
        }
      }
      Button(L10n.inputMethod(.clearPending, language: language)) { Task { await input.clearPending() } }.disabled(!input.isReady)
    }
    .onAppear { input.refreshInstallationState() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      input.refreshInstallationState()
    }
    .onReceive(
      DistributedNotificationCenter.default().publisher(
        for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))
    ) { _ in input.refreshInstallationState() }
    .onReceive(
      DistributedNotificationCenter.default().publisher(
        for: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String))
    ) { _ in input.refreshInstallationState() }
  }

  private func suggestionRow(_ suggestion: TypingVocabularySuggestion) -> some View {
    HStack {
      VStack(alignment: .leading) {
        Text(suggestion.phrase)
        Text(
          L10n.inputMethodSuggestionDetail(
            count: suggestion.count,
            applications: suggestion.applications.sorted().map(applicationName).joined(separator: ", "),
            language: language
          )
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      if suggestion.status == .pending {
        Button(L10n.inputMethod(.confirm, language: language)) { Task { await input.confirm(suggestion) } }
        Button(L10n.inputMethod(.ignore, language: language)) { Task { await input.ignore(suggestion.id) } }
      } else {
        Text(L10n.inputMethod(.confirmed, language: language)).foregroundStyle(.secondary)
      }
      Button(L10n.inputMethod(suggestion.ownsConfirmedRule ? .revokeVocabulary : .deleteSuggestion, language: language)) {
        Task { await input.remove(suggestion) }
      }
    }
  }
}
