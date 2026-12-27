import AppKit
import RillCore
import RillRecords
import SwiftUI
import XCTest

@testable import RillUI

final class RecordWorkspaceLayoutTests: XCTestCase {
  @MainActor
  func testNativeListTracksRecordIdentityAcrossSelectionAndReveal() async throws {
    _ = NSApplication.shared
    let store = RecordStore()
    for number in 0..<48 {
      _ = try await store.ingest(
        .init(payload: .text("Record \(number)"), provenance: .init(source: .init(kind: .user))), into: [])
    }
    let workspace = RecordWorkspaceModel(store: store)
    await workspace.refresh()
    let records = workspace.visibleRecords
    let host = NSHostingView(rootView: RecordWorkspaceView(workspace: workspace, language: .english))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    func findTable(in view: NSView) -> NSTableView? {
      if let table = view as? NSTableView, table.numberOfRows == records.count { return table }
      for child in view.subviews {
        if let table = findTable(in: child) { return table }
      }
      return nil
    }
    host.layoutSubtreeIfNeeded()
    await waitForMainRunLoopDefaultMode()
    host.layoutSubtreeIfNeeded()
    let table = try XCTUnwrap(findTable(in: host))
    table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
    await waitForMainRunLoopDefaultMode()
    XCTAssertEqual(workspace.selectedVisibleRecord?.id, records[3].id)
    let last = try XCTUnwrap(records.last)
    await workspace.revealRecord(last.id)
    await waitForMainRunLoopDefaultMode()
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(workspace.selectedVisibleRecord?.id, last.id)
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    while table.selectedRow != records.count - 1 || !table.rows(in: table.visibleRect).contains(records.count - 1) {
      if ContinuousClock.now >= deadline { break }
      await waitForMainRunLoopDefaultMode()
      host.layoutSubtreeIfNeeded()
    }
    XCTAssertEqual(table.selectedRow, records.count - 1)
    XCTAssertTrue(table.rows(in: table.visibleRect).contains(records.count - 1))
    await workspace.shutdown()
  }

  func testSplitThresholdAndSelectionDetermineTheVisiblePanesAtEveryWidth() {
    let threshold = RecordWorkspaceLayoutPolicy.splitMinimumWidth
    for width in stride(from: CGFloat.zero, through: 2 * threshold, by: 0.5) {
      for selected in [false, true] {
        let mode = RecordWorkspaceLayoutPolicy.presentation(availableWidth: width, hasSelectedRecord: selected)
        XCTAssertEqual(mode, width >= threshold ? .split : (selected ? .inspector : .list), "width=\(width), selected=\(selected)")
      }
    }
  }
}
