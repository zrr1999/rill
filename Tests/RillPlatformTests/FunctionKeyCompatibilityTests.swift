import ApplicationServices
import XCTest
@testable import RillPlatform

final class FunctionKeyCompatibilityTests: XCTestCase {
  func testFnEdgesAreBalancedAcrossRepeatedFlagEventsAndKeyCodeVariants() {
    for keyCode: CGKeyCode in [63, 179, 255] {
      // Each bit is a flagsChanged event. Consecutive equal bits are repeats.
      for sequence in 0..<64 {
        var recognizer = PushToTalkGestureRecognizer()
        var wasDown = false
        for bit in 0..<7 {
          let isDown = sequence & (1 << bit) != 0
          let output = recognizer.handle(type: .flagsChanged, keyCode: keyCode, flags: isDown ? [.maskSecondaryFn] : [])
          let expected: PushToTalkGestureRecognizerOutput
          switch (wasDown, isDown) {
          case (false, true): expected = .swallow(.pushToTalkPressed(.fnHold))
          case (true, false): expected = .swallow(.pushToTalkReleased(.fnHold))
          case (true, true): expected = .swallow(nil)
          case (false, false): expected = .passThrough
          }
          XCTAssertEqual(output, expected, "key=\(keyCode), sequence=\(sequence), bit=\(bit)")
          XCTAssertEqual(recognizer.activeGesture, isDown ? .fnHold : nil)
          wasDown = isDown
        }
      }
    }
  }

  func testFunctionFamilyPhantomFlagsDoNotStartPushToTalk() {
    for keyCode: CGKeyCode in [79, 123, 126, 115, 117] {
      var recognizer = PushToTalkGestureRecognizer()

      XCTAssertEqual(
        recognizer.handle(
          type: .flagsChanged,
          keyCode: keyCode,
          flags: [.maskSecondaryFn]
        ),
        .passThrough
      )
    }
  }

  func testModifierTransitionsWithFunctionFlagDoNotStartPushToTalk() {
    for keyCode: CGKeyCode in [57, 54, 55, 56, 60, 58, 61, 59, 62] {
      var recognizer = PushToTalkGestureRecognizer()

      XCTAssertEqual(
        recognizer.handle(
          type: .flagsChanged,
          keyCode: keyCode,
          flags: [.maskSecondaryFn]
        ),
        .passThrough
      )
    }
  }

  func testModifiedFunctionChordDoesNotStartAfterModifierRelease() {
    var recognizer = PushToTalkGestureRecognizer()

    let modifiedPress = recognizer.handle(
      type: .flagsChanged,
      keyCode: 63,
      flags: [.maskSecondaryFn, .maskShift]
    )
    let shiftRelease = recognizer.handle(
      type: .flagsChanged,
      keyCode: 56,
      flags: [.maskSecondaryFn]
    )
    let functionRelease = recognizer.handle(
      type: .flagsChanged,
      keyCode: 63,
      flags: []
    )
    let nextFunctionPress = recognizer.handle(
      type: .flagsChanged,
      keyCode: 63,
      flags: [.maskSecondaryFn]
    )

    XCTAssertEqual(modifiedPress, .passThrough)
    XCTAssertEqual(shiftRelease, .passThrough)
    XCTAssertEqual(functionRelease, .passThrough)
    XCTAssertEqual(nextFunctionPress, .swallow(.pushToTalkPressed(.fnHold)))
  }
}
