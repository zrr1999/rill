import AVFoundation
import RillCore
@testable import RillPlatform
import XCTest

@MainActor
final class MicrophonePermissionTests: XCTestCase {
  func testSetupAndManualRequestShareOnePromptAndRecheckAfterAnExternalChange() throws {
    var status = AVAuthorizationStatus.notDetermined
    var prompts: [@MainActor () -> Void] = []
    let gate = PermissionGate(
      readPermissions: {
        PermissionSnapshot(accessibility: .denied, microphone: PermissionGate.microphonePermission(for: status))
      },
      promptForMicrophone: { prompts.append($0) }
    )
    XCTAssertEqual(gate.microphone, .unknown)
    XCTAssertTrue(prompts.isEmpty)

    var updates: [PermissionState] = []
    gate.requestMicrophoneAccess { updates.append($0.microphone) }
    gate.requestMicrophoneAccess { updates.append($0.microphone) }
    XCTAssertEqual(prompts.count, 1)
    XCTAssertTrue(updates.isEmpty)
    status = .denied
    let complete = try XCTUnwrap(prompts.first)
    complete()
    XCTAssertEqual(updates, [.denied])

    for decision in [AVAuthorizationStatus.denied, .restricted, .authorized] {
      status = decision
      gate.requestMicrophoneAccess { updates.append($0.microphone) }
    }
    XCTAssertEqual(updates, [.denied, .denied, .denied, .granted])
    XCTAssertEqual(gate.snapshot, PermissionSnapshot(accessibility: .denied, microphone: .granted))
    XCTAssertEqual(prompts.count, 1)
  }
}
