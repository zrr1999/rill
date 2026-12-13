import AppKit
import RillCore
import SwiftUI
import XCTest
@testable import RillUI

@MainActor
final class RecordRouteEditorTests: NativeAccessibilityTestCase {
  func testScrollingReachesLowestPriorityDeliveryRuleWithoutMountingEveryCard() async throws {
    _ = NSApplication.shared
    if !NSApp.isRunning {
      NSApp.setActivationPolicy(.accessory)
      NSApp.finishLaunching()
    }
    let model = makeHarness().model
    let workspace = model.recordWorkspace
    await workspace.refresh()
    let target = try XCTUnwrap(workspace.snapshot.collections.first?.id)
    let rules = (1...120).map {
      DeliveryRouteRule(
        matcher: .init(targetBundleIdentifiers: ["org.example.source\($0)"]),
        priority: $0, sourceCollectionIDs: [target], sink: .systemClipboard)
    }
    await workspace.replaceDeliveryRules(rules)
    XCTAssertEqual(workspace.snapshot.deliveryRules.count, rules.count)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640), styleMask: .titled, backing: .buffered, defer: false)
    window.setAccessibilityIdentifier("route-\(UUID().uuidString)")
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let view = NSHostingView(rootView: RecordRouteEditorView(workspace: workspace, language: .english))
    view.sizingOptions = []
    window.contentView = view
    window.makeKeyAndOrderFront(nil)
    await settle(window)
    func labels() -> Set<String> { Set(accessibilityText(window).components(separatedBy: "\n")) }
    let initial = labels()
    XCTAssertTrue(initial.contains("org.example.source120"))
    XCTAssertFalse(initial.contains("org.example.source1"))
    func findScroll(_ node: NSView) -> NSScrollView? {
      if let scroll = node as? NSScrollView { return scroll }
      for child in node.subviews {
        if let scroll = findScroll(child) { return scroll }
      }
      return nil
    }
    let scroll = try XCTUnwrap(findScroll(view))
    await wait(window) {
      scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.documentRect.maxY - scroll.contentView.bounds.height))
      scroll.reflectScrolledClipView(scroll.contentView)
      return labels().contains("org.example.source1")
    }
    XCTAssertTrue(press(try XCTUnwrap(buttons(L10n.recordText(.edit, language: .english), in: window).last)))
    await wait(window) { window.attachedSheet != nil }
    let editor = try XCTUnwrap(window.attachedSheet)
    XCTAssertTrue(accessibilityText(editor).components(separatedBy: "\n").contains("org.example.source1"))
    window.endSheet(editor)
    await workspace.shutdown()
  }
}
