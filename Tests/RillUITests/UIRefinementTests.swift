import AppKit
import ApplicationServices
import RillTestSupport
import SwiftUI
import XCTest
@testable import RillCore
import RillRecords
@testable import RillUI

@MainActor
final class UIRefinementTests: NativeAccessibilityTestCase {
  func testDesktopEmptySearchKeepsRecoveryVisibleWithBothSourcesUnavailable() async throws {
    _ = NSApplication.shared
    if !NSApp.isRunning { NSApp.finishLaunching() }
    guard try await requireInteractiveDesktop() else { return }
    for language in AppLanguage.allCases {
      var query = "unavailable"
      let window = NSPanel(
        contentRect: NSRect(x: 100, y: 100, width: 620, height: 420),
        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
      window.title = "Search recovery " + UUID().uuidString
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(
        rootView: GlobalSearchResultsView(
          query: Binding(get: { query }, set: { query = $0 }), results: [], selectedResultID: nil,
          historySearchState: .failed, recordSearchState: .failed,
          historyFailureActionTitle: GlobalSearchText.historyRetry(language: language), language: language,
          focusRequest: 0, onMoveSelection: { _ in }, onSubmit: {}, onCancel: {},
          onHistorySearchFailureAction: {}, onHighlight: { _ in }, onSelect: { _ in }))
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      await settle(window)
      XCTAssertTrue(window.isKeyWindow)
      let clear = try XCTUnwrap(button(L10n.presentation(.clearSearch, language: language), in: window))
      let root = try XCTUnwrap(elements(in: window).first)
      let clearFrame = try accessibilityFrame(clear)
      XCTAssertGreaterThan(clearFrame.width, 0)
      XCTAssertGreaterThanOrEqual(clearFrame.height, 20)
      XCTAssertTrue(try accessibilityFrame(root).contains(clearFrame), "Recovery must be visible without scrolling the empty results.")
      XCTAssertTrue(press(clear))
      await settle(window)
      XCTAssertEqual(query, "")
    }
  }

  func testDesktopCompactOverlayKeepsEscapeAndNearLimitActionVisible() async throws {
    _ = NSApplication.shared
    if !NSApp.isRunning { NSApp.finishLaunching() }
    guard try await requireInteractiveDesktop() else { return }
    let size = NSSize(width: LiveSubtitleOverlayMetrics.compactSurfaceWidth, height: LiveSubtitleOverlayMetrics.compactSurfaceHeight)
    let window = NSPanel(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    window.title = UUID().uuidString
    window.setAccessibilityIdentifier(window.title)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    for language in AppLanguage.allCases {
      for elapsed in [8.0, 52, 58] {
        let snapshot = LiveSubtitleSnapshot(
          runID: UUID(), phase: .recording, networkUsage: .online, recordingStartedAt: Date().addingTimeInterval(-elapsed),
          maximumRecordingDurationSeconds: 60, canRemoveRecordingDurationLimit: true)
        window.contentView = NSHostingView(rootView: LiveSubtitleOverlay(snapshot: snapshot, language: language, expandedLayout: false, includesShadow: false))
        window.setContentSize(size)
        window.orderFront(nil)
        await settle(window)
        let tree = elements(in: window)
        let root = try accessibilityFrame(XCTUnwrap(tree.first))
        let escapeLabel = L10n.overlayText(.liveSubtitleEscapeHint, language: language)
        let escape = try XCTUnwrap(tree.first { string($0, kAXDescriptionAttribute) == escapeLabel || string($0, kAXValueAttribute) == escapeLabel })
        let escapeFrame = try accessibilityFrame(escape)
        XCTAssertTrue(root.contains(escapeFrame))
        XCTAssertGreaterThanOrEqual(escapeFrame.width, ("esc" as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .caption2)]).width)
        let action = button(L10n.overlayText(.liveSubtitleContinueNoTimeLimit, language: language), in: window)
        if elapsed >= 52 {
          let actionFrame = try accessibilityFrame(XCTUnwrap(action))
          XCTAssertTrue(root.contains(actionFrame))
          XCTAssertGreaterThan(actionFrame.width, 0)
          XCTAssertLessThanOrEqual(actionFrame.maxX, escapeFrame.minX)
        } else {
          XCTAssertNil(action)
        }
      }
    }
  }

  func testDesktopCopyFeedbackReturnsToTheReadyStateInEveryLanguage() async throws {
    _ = NSApplication.shared
    if !NSApp.isRunning { NSApp.finishLaunching() }
    guard try await requireInteractiveDesktop() else { return }
    let store = RecordStore()
    let text = "Draft 草稿 👋"
    let entry = try await store.reserveBufferInput(in: RecordBuffer.speechID)
    _ = try await store.ingest(
      .init(payload: .text(text), provenance: .init(source: .init(kind: .voiceInput))),
      into: [], fulfilling: entry, recognitionText: text)
    let workspace = RecordWorkspaceModel(store: store)
    var writes: [String] = []
    let model = makeHarness(recordWorkspace: workspace, writeClipboardTextAction: { writes.append($0) }).model
    let editor = workspace.buffers.editor
    editor.open()
    await editor.refresh()
    editor.select(entry)
    await editor.waitForPendingWrites()
    let window = NSPanel(
      contentRect: NSRect(x: 100, y: 100, width: 740, height: 520), styleMask: [.titled, .nonactivatingPanel],
      backing: .buffered, defer: false)
    window.title = UUID().uuidString
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = NSHostingView(rootView: RecordBufferDraftView(model: model))
    window.makeKeyAndOrderFront(nil)
    for language in AppLanguage.allCases {
      model.applyLanguage(language)
      await settle(window)
      let ready = L10n.recordPanel(.copy, language: language)
      let copied = L10n.presentation(.copied, language: language)
      let copy = try XCTUnwrap(button(ready, in: window))
      XCTAssertTrue(press(copy))
      await wait(window) { self.button(copied, in: window) != nil }
      XCTAssertTrue(press(try XCTUnwrap(button(copied, in: window))))
      await wait(window) { self.button(ready, in: window) != nil }
      XCTAssertNil(button(copied, in: window))
    }
    XCTAssertEqual(writes, Array(repeating: text, count: 2 * AppLanguage.allCases.count))
    await workspace.shutdown()
  }

  func testSearchResultTitleKeepsItsTextContrastWhenSelectionChanges() async throws {
    let size = NSSize(width: 460, height: 210)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    func render(title: String, selected: Bool) async throws -> NSBitmapImageRep {
      let result = GlobalSearchResult(
        destination: .settings(.decision), category: .settings, title: title, detail: nil, preview: nil,
        symbolName: "gear", searchableText: "match", timestamp: nil)
      let view = GlobalSearchResultsView(
        query: .constant("match"), results: [result], selectedResultID: selected ? result.id : nil,
        historySearchState: .loaded, historyFailureActionTitle: "", language: .english,
        focusRequest: 0, onMoveSelection: { _ in }, onSubmit: {}, onCancel: {}, onHistorySearchFailureAction: {},
        onHighlight: { _ in }, onSelect: { _ in })
      let host = NSHostingView(rootView: view)
      window.contentView = host
      window.setContentSize(size)
      await settle(window)
      let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: image)
      return image
    }

    for dark in [false, true] {
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      for selected in [false, true] {
        // Only the title differs. Solid block glyphs expose the ink even at 1× scale.
        let background = try await render(title: String(repeating: "　", count: 8), selected: selected)
        let title = try await render(title: String(repeating: "█", count: 8), selected: selected)
        var darkInk = 0
        var lightInk = 0
        for y in stride(from: 0, to: title.pixelsHigh, by: 2) {
          for x in stride(from: 0, to: title.pixelsWide, by: 2) {
            let before = try XCTUnwrap(background.colorAt(x: x, y: y)?.usingColorSpace(.genericGray))
            let after = try XCTUnwrap(title.colorAt(x: x, y: y)?.usingColorSpace(.genericGray))
            let delta = after.whiteComponent - before.whiteComponent
            if delta > 0.35 { lightInk += 1 }
            if delta < -0.35 { darkInk += 1 }
          }
        }
        XCTAssertGreaterThan(dark ? lightInk - darkInk : darkInk - lightInk, 20, "dark=\(dark), selected=\(selected)")
      }
    }
  }

  func testRecordSearchFieldTracksTheDisplayedPlaceholderAndSystemFont() async throws {
    func field(_ placeholder: String) -> RecordSearchField {
      .init(text: .constant("query"), placeholder: placeholder, onMove: { _ in }, onSubmit: {}, onDigit: { _ in }, onCancel: {})
    }
    let host = NSHostingView(rootView: field(""))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 64), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    for label in ["搜索记录", "Search records", "文書を検索"] {
      host.rootView = field(label)
      await settle(window)
      var pending: [NSView] = [host]
      var fields: [NSSearchField] = []
      while let view = pending.popLast() {
        if let field = view as? NSSearchField { fields.append(field) }
        pending.append(contentsOf: view.subviews)
      }
      XCTAssertEqual(fields.count, 1)
      let search = try XCTUnwrap(fields.first)
      XCTAssertEqual(search.placeholderString, label)
      XCTAssertEqual(search.accessibilityLabel(), label)
      XCTAssertEqual(search.font, NSFont.preferredFont(forTextStyle: .callout))
    }
  }

  private func accessibilityFrame(_ element: AXUIElement) throws -> CGRect {
    var positionValue: CFTypeRef?
    var sizeValue: CFTypeRef?
    XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue), .success)
    XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue), .success)
    let position = try XCTUnwrap(positionValue) as! AXValue
    let size = try XCTUnwrap(sizeValue) as! AXValue
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    XCTAssertTrue(AXValueGetValue(position, .cgPoint, &point))
    XCTAssertTrue(AXValueGetValue(size, .cgSize, &dimensions))
    return CGRect(origin: point, size: dimensions)
  }

  func testDeliveryTitleUsesOnlySuppliedTargetAndHandlesUnavailableName() {
    XCTAssertEqual(RecordDeliveryTitle.make(applicationName: " Notes ", language: .english), "Insert into Notes")
    XCTAssertEqual(RecordDeliveryTitle.make(applicationName: "备忘录", language: .simplifiedChinese), "插入到 备忘录")
    for name: String? in [nil, "", "  "] {
      XCTAssertEqual(
        RecordDeliveryTitle.make(applicationName: name, language: .english),
        L10n.recordText(.insertInPreviousApp, language: .english))
    }
  }

  func testBothHistoryWarningsNameTheConfiguredLimitInEveryLanguage() {
    for language in AppLanguage.allCases {
      let limit = language == .english ? "configured limit" : "设定上限"
      for key in [QuickRecordText.capacityWarning, .capacityFull] {
        let message = L10n.quickRecord(key, language: language)
        XCTAssertTrue(message.contains(limit), message)
        XCTAssertEqual(message.contains("50%"), key == .capacityWarning, message)
      }
    }
  }

  func testPresentationCopyIsLocalizedAndNeverFallsBackToKey() {
    for key in L10n.PresentationKey.allCases {
      for language in AppLanguage.allCases {
        let value = L10n.presentation(key, language: language)
        XCTAssertFalse(value.isEmpty)
        XCTAssertNotEqual(value, key.rawValue)
      }
    }
  }
}
