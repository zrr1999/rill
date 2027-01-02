import Foundation
import RillInputMethodContracts
import RillInputMethodIPC

@MainActor
final class InputMethodAppearanceObserver: NSObject {
  static let shared = InputMethodAppearanceObserver()
  private(set) var appearance = InputMethodAppearance.defaults
  private let store: InputMethodAppearanceStore
  private var lastStamp: InputMethodAppearanceStore.FileStamp?

  init(store: InputMethodAppearanceStore = InputMethodAppearanceStore()) {
    self.store = store
    super.init()
    reload()
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(appearanceChanged(_:)), name: InputMethodAppearanceStore.didChange,
      object: nil, suspensionBehavior: .deliverImmediately)
  }

  func reload() {
    let stamp = store.currentStamp()
    if let stamp, stamp == lastStamp { return }
    if let current = try? store.load() {
      appearance = current
      lastStamp = stamp
    }
  }

  @objc private func appearanceChanged(_ notification: Notification) { reload() }
}
