@preconcurrency import AVFoundation
import XCTest
import os
@testable import RillPlatform

final class MicrophoneCaptureTests: XCTestCase {
  func testDeviceSelectionSkipsTheDefaultAndReportsMissingOrIncompatibleAudioUnits() throws {
    func unexpectedUnit() -> AudioUnit? {
      XCTFail("The system default must not access the input unit")
      return nil
    }
    try MicrophoneInput.selectDevice(nil, on: unexpectedUnit())
    XCTAssertThrowsError(try MicrophoneInput.selectDevice(1, on: nil)) { error in
      XCTAssertEqual(error as? AppleVoiceProcessingAudioError, .inputDeviceUnavailable)
    }
    // A built-in effect has no device property and cannot change the actual input device.
    let effect = AVAudioUnitTimePitch()
    XCTAssertThrowsError(try MicrophoneInput.selectDevice(1, on: effect.audioUnit)) { error in
      guard case .inputDeviceConfigurationFailed(let status) = error as? AppleVoiceProcessingAudioError else {
        return XCTFail("The Core Audio status must reach the caller")
      }
      XCTAssertNotEqual(status, noErr)
    }
  }

  func testRawCaptureDeliversTheStrongestChannelWithoutVoiceProcessing() async throws {
    let engine = AVAudioEngine()
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
    let frames: AVAudioFrameCount = 1_024
    // Enter offline mode before accessing the input node. No physical devices participate.
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: frames)
    guard engine.isInManualRenderingMode else { return XCTFail("Expected offline audio") }

    let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    input.frameLength = frames
    let channels = try XCTUnwrap(input.floatChannelData)
    channels[0].update(repeating: 0, count: Int(frames))
    channels[1].update(repeating: 0.25, count: Int(frames))
    guard
      engine.inputNode.setManualRenderingInputPCMFormat(
        format,
        inputBlock: { count in
          count <= input.frameLength ? input.audioBufferList : nil
        })
    else { return XCTFail("Could not supply the synthetic microphone input") }
    engine.connect(engine.inputNode, to: engine.mainMixerNode, format: format)
    let session = LiveRawMicrophoneAudioEngineSession(inputDeviceID: nil, engine: engine)
    defer { session.stop() }
    try session.configureVoiceProcessing()
    let received = expectation(description: "Captured PCM")
    let samples = OSAllocatedUnfairLock(initialState: [Float]())
    let failures = OSAllocatedUnfairLock(initialState: [AppleVoiceProcessingAudioError]())
    try session.start(
      format: .speechRecognition,
      bufferHandler: { batch in
        samples.withLock {
          if $0.isEmpty {
            $0 = batch
            received.fulfill()
          }
        }
      },
      failureHandler: { failure in failures.withLock { $0.append(failure) } }
    )
    XCTAssertFalse(engine.inputNode.isVoiceProcessingEnabled)
    let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    for _ in 0..<16 {
      let status = try engine.renderOffline(frames, to: output)
      XCTAssertEqual(status, .success)
    }
    await fulfillment(of: [received], timeout: 2)
    let first = samples.withLock { $0 }
    XCTAssertFalse(first.isEmpty)
    XCTAssertTrue(first.allSatisfy { $0 == 0.25 })
    XCTAssertEqual(failures.withLock { $0 }, [])
  }
}
