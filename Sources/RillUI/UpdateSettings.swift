import RillCore
import SwiftUI

/// Only an explicit opt-in adds Nightly to Sparkle's unlabelled stable releases.
public enum UpdateChannel: String, CaseIterable, Sendable {
  case stable
  case nightly

  public init(stored: String?) {
    self = stored.flatMap(Self.init(rawValue:)) ?? .stable
  }

  public var allowedChannels: Set<String> { self == .nightly ? [rawValue] : [] }
}

@MainActor
@Observable
public final class UpdateSettings {
  public var channel: UpdateChannel {
    didSet {
      if channel != oldValue { changeChannel(channel) }
    }
  }
  var automaticallyDownloads: Bool {
    didSet {
      if automaticallyDownloads != oldValue { changeDownloads(automaticallyDownloads) }
    }
  }
  package var canCheckForUpdates = true
  private let changeChannel: (UpdateChannel) -> Void
  private let changeDownloads: (Bool) -> Void
  private let performCheck: () -> Void

  public init(
    channel: UpdateChannel, automaticallyDownloads: Bool, changeChannel: @escaping (UpdateChannel) -> Void,
    changeDownloads: @escaping (Bool) -> Void, checkForUpdates: @escaping () -> Void
  ) {
    self.channel = channel
    self.automaticallyDownloads = automaticallyDownloads
    self.changeChannel = changeChannel
    self.changeDownloads = changeDownloads
    self.performCheck = checkForUpdates
  }

  func checkForUpdates() {
    if canCheckForUpdates { performCheck() }
  }
}

package struct CheckForUpdatesButton: View {
  private let updates: UpdateSettings?
  private let language: AppLanguage

  package init(updates: UpdateSettings?, language: AppLanguage) {
    self.updates = updates
    self.language = language
  }

  package var body: some View {
    Button {
      updates?.checkForUpdates()
    } label: {
      Label(
        L10n.settingsText(.settingsUpdateCheck, language: language),
        systemImage: RillSystemSymbol.arrowTriangle2Circlepath.rawValue
      )
    }
    .disabled(updates?.canCheckForUpdates != true)
    .accessibilityIdentifier("check-for-updates")
  }
}

struct UpdateSettingsSection: View {
  @Bindable var updates: UpdateSettings
  let language: AppLanguage

  var body: some View {
    Section {
      Picker(text(.settingsUpdateChannel), selection: $updates.channel) {
        Text(text(.settingsUpdateStable)).tag(UpdateChannel.stable)
        Text(text(.settingsUpdateNightly)).tag(UpdateChannel.nightly)
      }
      .pickerStyle(.segmented)
      .frame(maxWidth: 260)
      Toggle(text(.settingsUpdateDownload), isOn: $updates.automaticallyDownloads)
      CheckForUpdatesButton(updates: updates, language: language)
        .labelStyle(.titleOnly)
        .foregroundStyle(.primary)
        .buttonStyle(.bordered)
    } header: {
      Label(text(.settingsUpdates), systemImage: RillSystemSymbol.arrowTriangle2Circlepath.rawValue)
    } footer: {
      Text(text(.settingsUpdateDescription))
    }
  }

  private func text(_ key: SettingsTextKey) -> String {
    L10n.settingsText(key, language: language)
  }
}
