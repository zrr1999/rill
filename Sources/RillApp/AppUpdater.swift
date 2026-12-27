import Combine
import Foundation
import RillUI
import Sparkle

@MainActor
final class AppUpdater: NSObject, SPUUpdaterDelegate {
  private static let channelKey = "updateChannel"
  private let host: Bundle
  private var availability: AnyCancellable?
  private lazy var updater = SPUUpdater(
    hostBundle: host, applicationBundle: host,
    userDriver: SPUStandardUserDriver(hostBundle: host, delegate: nil), delegate: self)

  lazy var settings = UpdateSettings(
    channel: UpdateChannel(stored: UserDefaults.standard.string(forKey: Self.channelKey)),
    automaticallyDownloads: updater.automaticallyDownloadsUpdates,
    changeChannel: { [weak self] channel in
      UserDefaults.standard.set(channel.rawValue, forKey: AppUpdater.channelKey)
      self?.updater.resetUpdateCycleAfterShortDelay()
    },
    changeDownloads: { [weak self] in self?.updater.automaticallyDownloadsUpdates = $0 },
    checkForUpdates: { [weak self] in self?.updater.checkForUpdates() }
  )

  init?(bundle: Bundle = .main) {
    // A local install, preflight, or test bundle must never replace itself with a release.
    guard bundle.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return nil }
    host = bundle
    super.init()
    do {
      try updater.start()
      availability = updater.publisher(for: \.canCheckForUpdates)
        .assign(to: \.canCheckForUpdates, on: settings)
    } catch {
      NSLog("Rill updater could not start: %@", error.localizedDescription)
      return nil
    }
  }

  func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    settings.channel.allowedChannels
  }
}
