import RillPlatform
import RillInputMethodContracts
import AppKit
import SwiftUI
import XCTest

@testable import RillCore
@testable import RillUI

@MainActor
final class MenuBarNativeMenuTests: XCTestCase {
  func testInputMethodNoticeRoutesToUpdateWithoutInstallingAndDisappearsAfterward() async throws {
    _ = NSApplication.shared
    let settings = UITestSettingsStore()
    let model = makeHarness(settingsStore: settings).model
    await model.waitForInitialVoiceConfiguration()
    var actual = InputMethodInstallationState.updateAvailable(installed: 3, bundled: 4)
    let input = InputMethodFeatureModel(
      settings: settings, privacy: { .defaults }, confirmRule: { _, id in (id, true) }, revokeRule: { _ in },
      install: { source in
        XCTAssertNil(source)
        actual = .enabled
      }, inspectInstallation: { actual })
    model.inputMethod = input
    let menu = NSHostingMenu(rootView: MenuBarStatusView(model: model))
    menu.update()
    let title = L10n.inputMethod(.updateNotice, language: model.settings.language)
    let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
    menu.performActionForItem(at: index)
    XCTAssertEqual(model.selectedSettingsPane, .input)
    XCTAssertEqual(model.settingsNavigationRequest?.section, .inputMethod)
    XCTAssertEqual(input.installationAction, .update)
    XCTAssertEqual(actual, .updateAvailable(installed: 3, bundled: 4))
    await input.installInputMethod()
    XCTAssertEqual(input.installationState, .enabled)
    XCTAssertEqual(input.installationAction, .repair)
    XCTAssertTrue(try XCTUnwrap(input.status).simplifiedChinese.contains("已更新"))
    for _ in 0..<12 where menu.items.contains(where: { $0.title == title }) {
      await waitForMainRunLoopDefaultMode()
      menu.update()
    }
    XCTAssertFalse(menu.items.contains { $0.title == title })
    await input.shutdown()
    await model.recordWorkspace.shutdown()
  }

  func testNativeMenuKeepsActionIconsAndOneSettingsEntryInBothLanguages() async throws {
    _ = NSApplication.shared
    for language in AppLanguage.allCases {
      let model = makeHarness(
        settingsStore: UITestSettingsStore(storage: [.interfaceLanguage: language.rawValue])
      ).model
      await model.waitForInitialVoiceConfiguration()
      var openedSections: [SidebarSection] = []
      var screenshotRequests = 0
      model.takeScreenshot = { screenshotRequests += 1 }
      let menu = NSHostingMenu(
        rootView: MenuBarStatusView(model: model, openMainWindow: { openedSections.append(model.selectedSidebarSection) })
          .labelStyle(.titleOnly)
      )
      menu.update()

      let destinations = menu.items.prefix { !$0.isSeparatorItem }
      XCTAssertEqual(
        destinations.map(\.title),
        [
          L10n.string(.menuOpenMainWindow, language: language),
          L10n.workspace(.allRecords, language: language),
          L10n.text(.sidebarStream, language: language),
          L10n.launcher(.menu, language: language),
          L10n.string(.menuOpenDrafts, language: language),
          L10n.text(.screenshotTitle, language: language),
        ])
      let first = try XCTUnwrap(destinations.first)
      XCTAssertEqual(first.keyEquivalent.lowercased(), "o")
      XCTAssertTrue(first.keyEquivalentModifierMask.contains(.command))
      XCTAssertTrue(first.keyEquivalentModifierMask.contains(.shift) || first.keyEquivalent == "O")
      let copyIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == L10n.string(.menuCopyLastResult, language: language) })
      let commands = menu.items[copyIndex...].filter { !$0.isSeparatorItem }
      XCTAssertEqual(commands.count, 8)
      let actions = Array(destinations) + commands
      for item in actions {
        XCTAssertNotNil(item.image, "Missing native menu icon: \(item.title)")
        XCTAssertNil(item.view, "Use native menu items: \(item.title)")
      }
      let settings = actions.filter { $0.title == L10n.text(.settingsTitle, language: language) }
      XCTAssertEqual(settings.count, 1)
      let settingsItem = try XCTUnwrap(settings.first)
      XCTAssertEqual(settingsItem.keyEquivalent, ",")
      let checkTitle = L10n.settingsText(.settingsUpdateCheck, language: language)
      let check = try XCTUnwrap(menu.item(withTitle: checkTitle))
      XCTAssertEqual(menu.index(of: check), menu.index(of: settingsItem) + 1)
      XCTAssertFalse(check.isEnabled)

      model.selectSidebarSection(.workflows)
      var didShowLauncher = false
      model.launcher.showPanel = { didShowLauncher = true }
      for index in 0..<4 { menu.performActionForItem(at: index) }
      XCTAssertEqual(openedSections, [.workflows, .records, .stream])
      XCTAssertTrue(didShowLauncher)
      XCTAssertEqual(screenshotRequests, 0)
      menu.performActionForItem(at: try XCTUnwrap(destinations.indices.last))
      XCTAssertEqual(screenshotRequests, 1)
      await model.recordWorkspace.shutdown()
    }
  }

  func testCheckForUpdatesTracksAvailabilityAndDoesNotOpenTheMainWindow() async throws {
    _ = NSApplication.shared
    let model = makeHarness().model
    await model.waitForInitialVoiceConfiguration()
    var channel = UpdateChannel.stable
    var checks: [UpdateChannel] = []
    let updates = UpdateSettings(
      channel: channel, automaticallyDownloads: false, changeChannel: { channel = $0 },
      changeDownloads: { _ in }, checkForUpdates: { checks.append(channel) })
    let menu = NSHostingMenu(
      rootView: MenuBarStatusView(model: model, openMainWindow: { XCTFail("Opened main window") })
        .environment(updates))
    let title = L10n.settingsText(.settingsUpdateCheck, language: model.settings.language)
    for (selection, available) in [(UpdateChannel.stable, true), (.nightly, false), (.nightly, true)] {
      updates.channel = selection
      updates.canCheckForUpdates = available
      await waitForMainRunLoopDefaultMode()
      menu.update()
      let item = try XCTUnwrap(menu.item(withTitle: title))
      XCTAssertEqual(item.isEnabled, available)
      menu.performActionForItem(at: menu.index(of: item))
    }
    XCTAssertEqual(checks, [.stable, .nightly])
    await model.recordWorkspace.shutdown()
  }

  func testShutdownMenuOmitsNavigationAndSeparators() {
    _ = NSApplication.shared
    let model = makeHarness().model
    model.beginApplicationShutdown()
    let menu = NSHostingMenu(rootView: MenuBarStatusView(model: model))
    menu.update()
    XCTAssertEqual(menu.items.first?.title, L10n.string(.applicationShutdownTitle, language: model.settings.language))
    XCTAssertNil(menu.item(withTitle: L10n.settingsText(.settingsUpdateCheck, language: model.settings.language)))
    XCTAssertFalse(menu.items.contains { $0.isSeparatorItem || $0.title == L10n.string(.menuOpenMainWindow, language: model.settings.language) })
  }

  func testVoiceMenuUsesWorkflowOutputChoices() async throws {
    _ = NSApplication.shared
    let workflows = try BuiltinWorkflowCatalog().manifest().workflows
    let model = makeHarness(
      workflows: workflows, settingsStore: UITestSettingsStore(storage: [.interfaceLanguage: AppLanguage.english.rawValue, .longRecordingModeEnabled: "false"])
    )
    .model
    await model.waitForInitialVoiceConfiguration()
    let menu = NSHostingMenu(rootView: MenuBarStatusView(model: model))
    menu.update()
    let voice = try XCTUnwrap(menu.items.first { $0.title == L10n.string(.menuVoiceInput, language: .english) }?.submenu)
    voice.update()
    let pendingTitle = L10n.resource("models.output.pending").string(for: .english)
    XCTAssertEqual(voice.items.first { $0.title == pendingTitle }?.state, .on)
    voice.performActionForItem(at: try XCTUnwrap(voice.items.firstIndex { $0.title == L10n.string(.menuLongRecordingToggle, language: .english) }))
    XCTAssertTrue(model.settings.longRecordingModeEnabled)
    voice.update()
    voice.performActionForItem(at: try XCTUnwrap(voice.items.firstIndex { $0.title == pendingTitle }))
    await model.flushPendingPersistenceWrites()
    let workflow = try XCTUnwrap(model.activeVoiceInputWorkflow)
    let action = try XCTUnwrap(workflow.plan.output.actions.last)
    XCTAssertFalse(model.isWorkflowOutputEnabled(action, index: 2, workflow: workflow))
    await model.recordWorkspace.shutdown()
  }

  func testClipboardSubmenuKeepsUnavailableActionsDisabled() async throws {
    _ = NSApplication.shared
    let model = makeHarness(
      settingsStore: UITestSettingsStore(
        storage: [.interfaceLanguage: AppLanguage.english.rawValue],
        unavailableKeys: [.systemClipboardCaptureEnabled]
      )
    ).model
    await model.waitForInitialVoiceConfiguration()
    let menu = NSHostingMenu(rootView: MenuBarStatusView(model: model))
    menu.update()
    let clipboard = try XCTUnwrap(menu.items.first { $0.title.hasPrefix("Clipboard ·") }?.submenu)
    clipboard.update()
    let toggle = try XCTUnwrap(clipboard.items.first { $0.title.contains("Clipboard Capture") })
    let ignore = try XCTUnwrap(clipboard.items.first { $0.title == "Ignore Next External Copy" })
    XCTAssertFalse(toggle.isEnabled)
    XCTAssertFalse(ignore.isEnabled)
    let copy = try XCTUnwrap(menu.items.first { $0.title == "Copy Last Transcription" })
    XCTAssertFalse(copy.isEnabled)
    await model.recordWorkspace.shutdown()
  }
}
