import RillTestSupport
import XCTest

@testable import RillCore
@testable import RillUI

@MainActor
final class ScreenshotSettingsTests: XCTestCase {
  func testRestoredScreenshotBindingIsReservedForOneCommandUntilCleared() async throws {
    let chord = KeyboardShortcut(keyCode: 1, modifiers: [.option, .command])
    let store = UITestSettingsStore(storage: [.screenshotHotkey: chord.storageString])
    let model = makeHarness(settingsStore: store).model
    await model.waitForInitialVoiceConfiguration()
    XCTAssertEqual(model.settings.screenshotShortcut, chord)
    let originalPanel = model.settings.recordPanelHotkeyBinding
    model.setBufferOutputHotkeyShortcut(chord)
    model.setRecordPanelHotkeyShortcut(chord)
    XCTAssertEqual(model.settings.bufferOutputHotkeyBinding, .keyboardShortcut(.outputNext))
    XCTAssertEqual(model.settings.recordPanelHotkeyBinding, originalPanel)

    var updates: [KeyboardShortcut?] = []
    model.updateScreenshotShortcut = { updates.append($0) }
    model.setScreenshotShortcut(.outputNext)
    XCTAssertTrue(model.screenshotShortcutConflict)
    XCTAssertEqual(model.settings.screenshotShortcut, chord)
    XCTAssertTrue(updates.isEmpty)

    model.setScreenshotShortcut(nil)
    await model.flushPendingPersistenceWrites()
    let disabled = try await store.string(forKey: .screenshotHotkey)
    XCTAssertEqual(disabled, "off")
    XCTAssertNil(model.settings.screenshotShortcut)
    XCTAssertFalse(model.screenshotShortcutConflict)
    model.setScreenshotShortcut(chord)
    await model.flushPendingPersistenceWrites()
    let stored = try await store.string(forKey: .screenshotHotkey)
    XCTAssertEqual(stored, chord.storageString)
    XCTAssertEqual(updates, [nil, chord])
  }

  func testScreenshotOffByDefaultAndRejectsSystemWeftAndPanelChords() async throws {
    let panel = KeyboardShortcut(keyCode: 1, modifiers: [.control, .command])
    let store = UITestSettingsStore(storage: [.recordPanelHotkey: panel.storageString])
    let model = makeHarness(settingsStore: store).model
    await model.waitForInitialVoiceConfiguration()
    model.setScreenshotShortcut(panel)
    XCTAssertTrue(model.screenshotShortcutConflict)
    for keyCode: UInt16 in [19, 20, 21, 23, 22] {
      model.setScreenshotShortcut(.init(keyCode: keyCode, modifiers: [.shift, .command]))
      XCTAssertTrue(model.screenshotShortcutConflict)
      model.setScreenshotShortcut(.init(keyCode: keyCode, modifiers: [.control, .shift, .command]))
      XCTAssertTrue(model.screenshotShortcutConflict)
    }
    XCTAssertNil(model.settings.screenshotShortcut)
    await model.flushPendingPersistenceWrites()
    let stored = try await store.string(forKey: .screenshotHotkey)
    XCTAssertNil(stored)
  }
}
