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
  private let changeChannel: (UpdateChannel) -> Void
  private let changeDownloads: (Bool) -> Void
  let checkForUpdates: () -> Void

  public init(
    channel: UpdateChannel, automaticallyDownloads: Bool, changeChannel: @escaping (UpdateChannel) -> Void,
    changeDownloads: @escaping (Bool) -> Void, checkForUpdates: @escaping () -> Void
  ) {
    self.channel = channel
    self.automaticallyDownloads = automaticallyDownloads
    self.changeChannel = changeChannel
    self.changeDownloads = changeDownloads
    self.checkForUpdates = checkForUpdates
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
      Toggle(text(.settingsUpdateDownload), isOn: $updates.automaticallyDownloads)
      Button(action: updates.checkForUpdates) {
        Text(text(.settingsUpdateCheck)).foregroundStyle(.primary)
      }
      .buttonStyle(.bordered)
    } header: {
      Label(text(.settingsUpdates), systemImage: "arrow.triangle.2.circlepath")
    } footer: {
      Text(text(.settingsUpdateDescription))
    }
  }

  private func text(_ key: SettingsTextKey) -> String {
    L10n.settingsText(key, language: language)
  }
}
