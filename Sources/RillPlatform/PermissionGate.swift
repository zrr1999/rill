import AppKit
import AVFoundation
import ApplicationServices
import LocalAuthentication
import Observation
import RillCore

@MainActor
@Observable
public final class PermissionGate: @unchecked Sendable {
  public private(set) var accessibility: PermissionState = .unknown
  public private(set) var microphone: PermissionState = .unknown
  private let readPermissions: () -> PermissionSnapshot
  private let promptForMicrophone: (@escaping @MainActor () -> Void) -> Void
  @ObservationIgnored private var isRequestingMicrophoneAccess = false

  public convenience init() {
    self.init(
      readPermissions: {
        PermissionSnapshot(accessibility: AXIsProcessTrusted() ? .granted : .denied, microphone: Self.microphonePermission())
      },
      promptForMicrophone: { completion in
        AVCaptureDevice.requestAccess(for: .audio) { _ in
          Task { @MainActor in completion() }
        }
      }
    )
  }

  init(
    readPermissions: @escaping () -> PermissionSnapshot,
    promptForMicrophone: @escaping (@escaping @MainActor () -> Void) -> Void
  ) {
    self.readPermissions = readPermissions
    self.promptForMicrophone = promptForMicrophone
    refresh()
  }

  public func refresh() {
    let permissions = readPermissions()
    accessibility = permissions.accessibility
    microphone = permissions.microphone
  }

  /// A fresh, non-prompting check for both shortcut admission and device startup.
  public nonisolated static func microphonePermission(
    for status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
  ) -> PermissionState {
    switch status {
    case .authorized: .granted
    case .notDetermined: .unknown
    case .denied, .restricted: .denied
    @unknown default: .denied
    }
  }

  public var snapshot: PermissionSnapshot {
    PermissionSnapshot(accessibility: accessibility, microphone: microphone)
  }

  public func authenticateDeviceOwner(reason: String) async throws -> Bool {
    try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
  }

  public func requestAccessibilityAccess() {
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
    refresh()
  }

  public func requestMicrophoneAccess(onUpdate: @escaping @MainActor (PermissionSnapshot) -> Void = { _ in }) {
    guard !isRequestingMicrophoneAccess else { return }
    refresh()
    guard microphone == .unknown else {
      onUpdate(snapshot)
      return
    }
    isRequestingMicrophoneAccess = true
    promptForMicrophone { [weak self] in
      guard let self else { return }
      self.isRequestingMicrophoneAccess = false
      self.refresh()
      onUpdate(self.snapshot)
    }
  }

  /// Requests permission to observe global keyboard input. The returned
  /// value is only a TCC preflight result; callers must still verify that the
  /// event tap itself can be installed.
  @discardableResult
  public func requestGlobalInputAccess() -> Bool {
    let granted = CGRequestListenEventAccess()
    if !granted {
      openInputMonitoringSettings()
    }
    return granted
  }

  nonisolated public static func hasGlobalInputAccess() -> Bool {
    CGPreflightListenEventAccess()
  }

  public func openAccessibilitySettings() {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
      return
    }
    NSWorkspace.shared.open(url)
  }

  public func openMicrophoneSettings() {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
      return
    }
    NSWorkspace.shared.open(url)
  }

  public func openInputMonitoringSettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
      )
    else {
      return
    }
    NSWorkspace.shared.open(url)
  }
}
