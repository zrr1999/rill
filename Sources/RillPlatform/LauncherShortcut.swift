import Carbon
import Foundation

/// The launcher's optional ⌘ Space binding is registered with the OS, independent
/// of Rill's modifier-only recording shortcuts and its accessibility event tap.
@MainActor
package final class LauncherShortcut {
  private static let identifier = EventHotKeyID(signature: 0x52696C6C, id: 1)
  typealias Reserve = @MainActor (EventHotKeyID, EventTargetRef) -> (() -> Void)?
  private let reserve: Reserve
  private var release: (() -> Void)?
  private var handler: EventHandlerRef?
  private var callback: (() -> Void)?
  private var isPressed = false

  package convenience init() {
    self.init(reserve: Self.reserveCommandSpace)
  }

  init(reserve: @escaping Reserve) {
    self.reserve = reserve
  }

  package func update(_ action: (@MainActor () -> Void)?) -> Bool {
    stop()
    guard let action else { return true }
    guard let target = GetApplicationEventTarget() else { return false }
    let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
    }
    let status = InstallEventHandler(
      target,
      { _, event, context in
        guard let context, let event else { return OSStatus(eventNotHandledErr) }
        return MainActor.assumeIsolated {
          Unmanaged<LauncherShortcut>.fromOpaque(context).takeUnretainedValue().handle(event)
        }
      }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    guard status == noErr, let release = reserve(Self.identifier, target) else {
      stop()
      return false
    }
    self.release = release
    callback = action
    return true
  }

  private static func reserveCommandSpace(_ identifier: EventHotKeyID, _ target: EventTargetRef) -> (() -> Void)? {
    var shortcuts: Unmanaged<CFArray>?
    var registration: EventHotKeyRef?
    guard CopySymbolicHotKeys(&shortcuts) == noErr,
      let values = shortcuts?.takeRetainedValue() as? [[String: NSNumber]],
      !hasConflict(values),
      RegisterEventHotKey(
        UInt32(kVK_Space), UInt32(cmdKey), identifier,
        target, UInt32(kEventHotKeyExclusive), &registration) == noErr, let registration
    else { return nil }
    return { UnregisterEventHotKey(registration) }
  }

  static func hasConflict(_ values: [[String: NSNumber]]) -> Bool {
    values.contains {
      $0["kHISymbolicHotKeyEnabled"]?.boolValue == true
        && $0["kHISymbolicHotKeyCode"]?.intValue == kVK_Space
        && $0["kHISymbolicHotKeyModifiers"]?.intValue == cmdKey
    }
  }

  private func handle(_ event: EventRef) -> OSStatus {
    var key = EventHotKeyID()
    guard
      GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &key
      ) == noErr, key.signature == Self.identifier.signature, key.id == Self.identifier.id
    else { return OSStatus(eventNotHandledErr) }
    let wasPressed = isPressed
    isPressed = GetEventKind(event) == kEventHotKeyPressed
    if isPressed && !wasPressed { callback?() }
    return noErr
  }

  private func stop() {
    release?()
    if let handler { RemoveEventHandler(handler) }
    release = nil
    handler = nil
    callback = nil
    isPressed = false
  }

  isolated deinit { stop() }
}
