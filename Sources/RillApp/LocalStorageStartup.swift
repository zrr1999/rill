import AppKit
import Combine
import Observation

/// Delay the entire service graph while the protection key is unavailable.
/// A notification is only a hint to retry. Only opening storage can make the app ready.
@MainActor @Observable
final class LocalStorageStartup<Value> {
  private(set) var value: Value?
  @ObservationIgnored private var subscription: AnyCancellable?

  func start(
    retryEvents: @MainActor () -> AnyPublisher<Void, Never> = LocalStorageStartup.retryEvents,
    open: @escaping @MainActor () -> Value?
  ) {
    guard value == nil, subscription == nil else { return }
    if let result = open() {
      value = result
      return
    }

    // The retry publisher delivers on the main run loop. Keep each attempt,
    // cancellation and publication in one turn, including during termination.
    subscription = retryEvents().sink { [weak self] in
      guard let self, self.subscription != nil, let result = open() else { return }
      self.stopRetrying()
      self.value = result
    }
  }

  func stopRetrying() {
    subscription = nil
  }

  private static func retryEvents() -> AnyPublisher<Void, Never> {
    let workspace = NSWorkspace.shared.notificationCenter
    let hints = DistributedNotificationCenter.default()
      .publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
      .merge(
        with: workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
        workspace.publisher(for: NSWorkspace.didWakeNotification),
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      )
      .map { _ in () }
    // Unlock may precede observer installation or Keychain readiness. Keep a
    // low-frequency fallback only for the lifetime of the waiting state.
    return Timer.publish(every: 10, tolerance: 1, on: .main, in: .common)
      .autoconnect()
      .map { _ in () }
      .merge(with: hints)
      .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
      .eraseToAnyPublisher()
  }
}
