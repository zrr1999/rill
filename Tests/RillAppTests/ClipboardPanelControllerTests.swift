@testable import RillApp
@testable import RillRecords
@testable import RillWorkflows
import RillDomainTestSupport
import RillTestSupport
import AppKit
import XCTest
@testable import RillCore
@testable import RillUI

private actor RecordPanelDeliveryProbe {
  struct Snapshot: Sendable {
    var subjects: [RecordReuseSubject] = []
    var targets: [FocusedApplicationTargetIdentity] = []
  }

  private var state = Snapshot()

  func record(_ subject: RecordReuseSubject, target: FocusedApplicationTargetIdentity) {
    state.subjects.append(subject)
    state.targets.append(target)
  }

  func snapshot() -> Snapshot {
    state
  }
}

private actor RecordPanelPasteProbe {
  struct Snapshot: Sendable {
    var restoredTargets: [FocusedApplicationTargetIdentity] = []
    var currentTarget: FocusedApplicationTargetIdentity?
    var actionTargets: [FocusedApplicationTargetIdentity] = []
    var abortCount = 0
    var shutdownCount = 0
  }

  private var state = Snapshot()

  func restore(
    _ restoredTarget: FocusedApplicationTargetIdentity,
    thenCurrentTarget: FocusedApplicationTargetIdentity
  ) {
    state.restoredTargets.append(restoredTarget)
    state.currentTarget = thenCurrentTarget
  }

  func recordAction(_ target: FocusedApplicationTargetIdentity) {
    state.actionTargets.append(target)
  }

  func recordAbort() {
    state.abortCount += 1
  }

  func recordShutdown() {
    state.shutdownCount += 1
  }

  func snapshot() -> Snapshot {
    state
  }
}

private actor RecordPanelOperationGate {
  private var isStarted = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func hold() async {
    isStarted = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    await withCheckedContinuation { continuation in
      releaseWaiters.append(continuation)
    }
  }

  func waitUntilStarted() async {
    guard !isStarted else { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func release() {
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }
}

@MainActor
final class RecordPanelControllerTests: XCTestCase {
  func testDesktopUnifiedPanelPreservesEditorUndoAndCompositionAcrossModesAndReopening() async throws {
    guard try await requireInteractiveDesktop() else { return }
    let workspace = RecordWorkspaceModel(store: RecordStore())
    let model = makeModel(recordWorkspace: workspace)
    let controller = RecordPanelController(pasteTargetProvider: { nil }, pasteTargetRestorer: { _ in false }, reduceMotionProvider: { true })
    let application = NSApplication.shared
    let existing = Set(application.windows.map(\.windowNumber))
    controller.show(
      model: model, mode: .drafts,
      deliverSelection: { _, _ in
        XCTFail("Mode changes cannot deliver records")
        return .blocked
      }, onDeliveryAbort: {})
    let editor = workspace.buffers.editor
    editor.newItem()
    await editor.waitForPendingWrites()
    let window = try XCTUnwrap(
      application.windows.first { $0.identifier?.rawValue == "record-panel.page" && $0.isVisible && !existing.contains($0.windowNumber) })
    let pageFrame = window.frame
    func nativeEditor(in view: NSView) -> NSTextView? {
      if let text = view as? NSTextView, text.accessibilityIdentifier() == "record-buffer.editor" { return text }
      return view.subviews.lazy.compactMap { nativeEditor(in: $0) }.first
    }
    let content = try XCTUnwrap(window.contentView)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while nativeEditor(in: content) == nil, ContinuousClock.now < deadline { await waitForMainRunLoopDefaultMode() }
    let native = try XCTUnwrap(nativeEditor(in: content))
    XCTAssertTrue(window.isKeyWindow)
    XCTAssertTrue(window.makeFirstResponder(native))
    native.insertText("保留这段编辑", replacementRange: NSRange(location: 0, length: 0))
    native.breakUndoCoalescing()
    XCTAssertTrue(native.undoManager?.canUndo == true)
    workspace.buffers.message = L10n.bufferOutputMessage(.rejected)
    XCTAssertEqual(controller.presentation.mode, .drafts)
    XCTAssertTrue(
      window.firstResponder === native,
      "Asynchronous output status must preserve the active editor and caret.")
    let sessionID = editor.session?.id
    controller.selectMode(.collections)
    controller.quickPanelModel?.setSearchText("保留")
    controller.selectMode(.drafts)
    XCTAssertEqual(controller.quickPanelModel?.searchText, "保留")
    controller.dismiss()
    XCTAssertFalse(controller.isVisible)
    XCTAssertEqual(window.frame, pageFrame)
    XCTAssertFalse(window.isVisible)
    XCTAssertFalse(controller.digitSelectionHandler?(0) ?? true)
    controller.show(
      model: model, deliverSelection: { _, _ in .blocked }, onDeliveryAbort: {})
    await editor.waitForPendingWrites()
    let focusDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while (!window.isKeyWindow || window.firstResponder !== native || !native.isEditable), controller.isVisible, ContinuousClock.now < focusDeadline {
      await waitForMainRunLoopDefaultMode()
    }
    XCTAssertTrue(controller.isVisible)
    XCTAssertTrue(window.isKeyWindow)
    XCTAssertTrue(window.firstResponder === native)
    XCTAssertTrue(native.isEditable)
    XCTAssertEqual(controller.presentation.mode, .drafts)
    XCTAssertTrue(nativeEditor(in: try XCTUnwrap(window.contentView)) === native)
    XCTAssertEqual(editor.session?.id, sessionID)
    XCTAssertEqual(native.string, "保留这段编辑")
    XCTAssertEqual(controller.quickPanelModel?.searchText, "")
    XCTAssertEqual(window.frame, pageFrame)
    native.undoManager?.undo()
    XCTAssertEqual(native.string, "")
    native.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    XCTAssertTrue(native.hasMarkedText())
    controller.selectMode(.collections)
    controller.dismiss()
    XCTAssertEqual(controller.presentation.mode, .drafts)
    XCTAssertTrue(controller.isVisible)
    XCTAssertTrue(native.hasMarkedText())
    native.unmarkText()
    await controller.shutdown()
    await workspace.shutdown()
  }

  func testDesktopOpeningAndReopeningRoutesTypingToSearchWithoutAnExtraClick() async throws {
    guard try await requireInteractiveDesktop() else { return }
    let store = RecordStore()
    _ = try await store.ingest(.init(payload: .text("searchable history"), provenance: .init(source: .init(kind: .systemClipboard))), into: [])
    let model = makeModel(recordWorkspace: RecordWorkspaceModel(store: store))
    let controller = RecordPanelController(
      pasteTargetProvider: { nil }, pasteTargetRestorer: { _ in false }, reduceMotionProvider: { true })
    let existingWindowNumbers = Set(NSApplication.shared.windows.map(\.windowNumber))
    func searchField(in view: NSView) -> NSSearchField? {
      if let field = view as? NSSearchField { return field }
      return view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }
    for _ in 0..<2 {
      controller.show(
        model: model,
        deliverSelection: { _, _ in
          XCTFail("Searching must not deliver a record")
          return .blocked
        }, onDeliveryAbort: {})
      let window = try XCTUnwrap(
        NSApp.windows.first {
          $0.identifier?.rawValue == "record-panel.page" && $0.isVisible && !existingWindowNumbers.contains($0.windowNumber)
        })
      window.contentView?.layoutSubtreeIfNeeded()
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      while controller.quickPanelModel?.results.count != 1, ContinuousClock.now < deadline {
        await Task.yield()
      }
      let field = try XCTUnwrap(searchField(in: XCTUnwrap(window.contentView)))
      XCTAssertTrue(window.isKeyWindow)
      let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
      XCTAssertTrue(field.currentEditor() === editor)
      try press("s", keyCode: 1, in: window)
      XCTAssertEqual(field.stringValue, "s")
      XCTAssertEqual(controller.quickPanelModel?.searchText, "s")
      controller.dismiss()
    }
    await controller.shutdown()
  }

  func testDesktopReturnPastesTheHighlightedRecordFromSearchAndList() async throws {
    guard try await requireInteractiveDesktop() else { return }
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let store = RecordStore()
    for text in ["Earlier note", "Latest note"] {
      _ = try await store.ingest(.init(payload: .text(text), provenance: .init(source: .init(kind: .systemClipboard))), into: [])
    }
    let workspace = RecordWorkspaceModel(store: store)
    let model = makeModel(recordWorkspace: workspace)
    let controller = RecordPanelController(
      pasteTargetProvider: { target }, pasteTargetRestorer: { $0 == target }, reduceMotionProvider: { true })
    addTeardownBlock {
      await controller.shutdown()
      await workspace.shutdown()
    }

    enum Input: CaseIterable { case search, click, list, keypad, doubleClick }
    for input in Input.allCases {
      let probe = RecordPanelDeliveryProbe()
      let delivered = expectation(description: "Paste once from \(input)")
      controller.show(
        model: model,
        deliverSelection: { subject, destination in
          await probe.record(subject, target: destination)
          delivered.fulfill()
          return .delivered
        }, onDeliveryAbort: { XCTFail("The original target is available") })
      let session = try XCTUnwrap(controller.quickPanelModel)
      await session.waitForSearch()
      let panel = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "record-panel.page" && $0.isVisible })
      let table = try await resultsTable(in: panel)
      XCTAssertTrue(panel.isKeyWindow)
      let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
      XCTAssertEqual((editor.delegate as? NSSearchField)?.accessibilityIdentifier(), "records.quick-search")
      let expected = try XCTUnwrap(session.subject(at: 1))
      switch input {
      case .search:
        editor.setMarkedText("note", selectedRange: NSRange(location: 4, length: 0), replacementRange: editor.selectedRange())
        await session.waitForSearch()
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertNotNil(session.selectedRecord)
        try press("\r", keyCode: 36, in: panel)
        XCTAssertTrue(controller.isVisible, "Composition takes precedence over pasting")
        editor.unmarkText()
        editor.insertText("no such note", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try press("\r", keyCode: 36, in: panel)
        XCTAssertTrue(controller.isVisible, "Return must not paste a result from a superseded query")
        await session.waitForSearch()
        XCTAssertNil(session.selectedRecord)
        try press("\r", keyCode: 36, in: panel)
        XCTAssertTrue(controller.isVisible)
        editor.insertText("note", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await session.waitForSearch()
        try press("\u{F701}", keyCode: 125, in: panel)
      case .click, .list, .keypad:
        try clickResult(row: 1, in: table, panel: panel, count: 1)
        // AppKit can leave focus in search after a click. Also exercise list focus explicitly.
        if input != .click { XCTAssertTrue(panel.makeFirstResponder(table)) }
      case .doubleClick:
        try clickResult(row: 1, in: table, panel: panel, count: 2)
      }
      if input != .doubleClick {
        XCTAssertEqual(session.selectedRecord?.reuseSubject, expected)
        if input == .list || input == .search {
          try press("\r", keyCode: 36, in: panel, modifiers: .shift)
          XCTAssertTrue(controller.isVisible, "Shift-Return must not paste from \(input)")
          try press("\r", keyCode: 36, in: panel, repeatKey: true)
          XCTAssertTrue(controller.isVisible, "Key repeat must not paste from \(input)")
        }
        if input == .keypad {
          try press("\u{3}", keyCode: 76, in: panel, modifiers: .numericPad)
        } else {
          try press("\r", keyCode: 36, in: panel)
        }
      }
      await fulfillment(of: [delivered], timeout: 2)
      XCTAssertFalse(controller.isVisible)
      let result = await probe.snapshot()
      XCTAssertEqual(result.subjects, [expected])
      XCTAssertEqual(result.targets, [target])
    }
  }

  private func press(_ characters: String, keyCode: UInt16, in panel: NSWindow, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) throws {
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeatKey, keyCode: keyCode))
    // Dequeue as the application event loop does so the field editor sees the current key.
    NSApp.postEvent(event, atStart: true)
    let key = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
    NSApp.sendEvent(key)
  }

  private func resultsTable(in panel: NSWindow) async throws -> NSTableView {
    func find(in view: NSView) -> NSTableView? {
      if let table = view as? NSTableView, table.numberOfRows == 2 { return table }
      return view.subviews.lazy.compactMap { find(in: $0) }.first
    }
    let content = try XCTUnwrap(panel.contentView)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while (find(in: content) == nil || !(panel.firstResponder is NSTextView)), ContinuousClock.now < deadline {
      await waitForMainRunLoopDefaultMode()
    }
    return try XCTUnwrap(find(in: content))
  }

  private func clickResult(row: Int, in table: NSTableView, panel: NSWindow, count: Int) throws {
    let rect = table.rect(ofRow: row)
    let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    for click in 1...count {
      func mouseEvent(_ type: NSEvent.EventType) throws -> NSEvent {
        try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, eventNumber: click, clickCount: click, pressure: type == .leftMouseDown ? 1 : 0))
      }
      panel.sendEvent(try mouseEvent(.leftMouseDown))
      panel.sendEvent(try mouseEvent(.leftMouseUp))
    }
  }

  func testMarkedTextPreventsBothPanelDigitDispatchPathsFromPasting() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let store = RecordStore()
    let record = try await store.ingest(.init(payload: .text("中文 history"), provenance: .init(source: .init(kind: .systemClipboard))), into: [])
    let workspace = RecordWorkspaceModel(store: store)
    let probe = RecordPanelDeliveryProbe()
    let delivered = expectation(description: "Committed IME query can deliver its visible result")
    let controller = RecordPanelController(
      pasteTargetProvider: { target }, pasteTargetRestorer: { _ in true }, reduceMotionProvider: { true })
    let existingWindowNumbers = Set(NSApplication.shared.windows.map(\.windowNumber))
    controller.show(
      model: makeModel(recordWorkspace: workspace),
      deliverSelection: { subject, target in
        await probe.record(subject, target: target)
        delivered.fulfill()
        return .delivered
      }, onDeliveryAbort: {})
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while controller.quickPanelModel?.results.isEmpty != false, ContinuousClock.now < deadline { await Task.yield() }
    let window = try XCTUnwrap(
      NSApp.windows.first { $0.identifier?.rawValue == "record-panel.page" && $0.isVisible && !existingWindowNumbers.contains($0.windowNumber) })
    window.contentView?.layoutSubtreeIfNeeded()
    func searchField(in view: NSView) -> NSSearchField? {
      if let field = view as? NSSearchField { return field }
      return view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }
    let field = try XCTUnwrap(searchField(in: XCTUnwrap(window.contentView)))
    XCTAssertTrue(window.makeFirstResponder(field))
    let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
    editor.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
        context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
    _ = window.performKeyEquivalent(with: event)
    window.keyDown(with: event)
    await waitForPasteWork()
    let marked = await probe.snapshot()
    XCTAssertTrue(marked.subjects.isEmpty)
    XCTAssertTrue(controller.isVisible)
    editor.unmarkText()
    // Committing the composition may update the query before the shortcut arrives.
    let searchDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while (controller.quickPanelModel?.isSearching == true || controller.quickPanelModel?.results.isEmpty != false),
      ContinuousClock.now < searchDeadline
    { await Task.yield() }
    XCTAssertEqual(controller.quickPanelModel?.results.map(\.id), [record.id])
    XCTAssertTrue(window.performKeyEquivalent(with: event))
    await fulfillment(of: [delivered], timeout: 2)
    let unmarked = await probe.snapshot()
    XCTAssertEqual(unmarked.subjects.map(\.recordID), [record.id])
    XCTAssertEqual(unmarked.targets, [target])
    await controller.shutdown()
  }

  func testAutoHideAndEscapeRespectPanelOwnership() {
    for hasSheet in [false, true] {
      XCTAssertEqual(RecordPanelModalPolicy.escapeDestination(hasAttachedSheet: hasSheet), hasSheet ? .attachedSheet : .panel)
      for visible in [false, true] {
        for suppressed in [false, true] {
          XCTAssertEqual(
            RecordPanelModalPolicy.shouldAutoHide(isVisible: visible, hasAttachedSheet: hasSheet, isSuppressed: suppressed),
            visible && !hasSheet && !suppressed,
            "visible=\(visible), sheet=\(hasSheet), suppressed=\(suppressed)"
          )
        }
      }
    }
  }

  func testCancelledFocusLossDelayCannotContinueToAutoHideDecision() async {
    let delayTask = Task {
      await RecordPanelModalPolicy.waitForAutoHideDelay(.seconds(5))
    }

    await Task.yield()
    delayTask.cancel()

    let shouldContinue = await delayTask.value
    XCTAssertFalse(shouldContinue)
  }

  func testPasteCallbackKeepsLockedTargetWhenAnotherAppStealsFocusAfterRestore() async throws {
    let targetA = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.EditorA")
    let targetB = try makeTarget(processIdentifier: 84, bundleIdentifier: "com.example.EditorB")
    let probe = RecordPanelPasteProbe()
    let controller = RecordPanelController(
      pasteTargetProvider: { targetA },
      pasteTargetRestorer: { restoredTarget in
        await probe.restore(restoredTarget, thenCurrentTarget: targetB)
        return true
      }
    )

    controller.useSelectedItem(
      { target in await probe.recordAction(target) },
      onAbort: { await probe.recordAbort() }
    )
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertEqual(result.restoredTargets, [targetA])
    XCTAssertEqual(result.currentTarget, targetB)
    XCTAssertEqual(result.actionTargets, [targetA])
    XCTAssertEqual(result.abortCount, 0)
  }

  func testPasteAbortsBeforeRestorationWhenNoTargetCanBeLocked() async throws {
    let fallback = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let controller = RecordPanelController(
      pasteTargetProvider: { nil },
      pasteTargetRestorer: { restoredTarget in
        await probe.restore(restoredTarget, thenCurrentTarget: fallback)
        return true
      }
    )

    controller.useSelectedItem(
      { target in await probe.recordAction(target) },
      onAbort: { await probe.recordAbort() }
    )
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertTrue(result.restoredTargets.isEmpty)
    XCTAssertTrue(result.actionTargets.isEmpty)
    XCTAssertEqual(result.abortCount, 1)
  }

  func testPasteAbortsWhenLockedTargetCannotBeRestored() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let controller = RecordPanelController(
      pasteTargetProvider: { target },
      pasteTargetRestorer: { restoredTarget in
        await probe.restore(restoredTarget, thenCurrentTarget: target)
        return false
      }
    )

    controller.useSelectedItem(
      { actionTarget in await probe.recordAction(actionTarget) },
      onAbort: { await probe.recordAbort() }
    )
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertEqual(result.restoredTargets, [target])
    XCTAssertTrue(result.actionTargets.isEmpty)
    XCTAssertEqual(result.abortCount, 1)
  }

  func testShutdownSealsNewPasteWorkAndDrainsAcceptedTargetRestore() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let restoreGate = RecordPanelOperationGate()
    let controller = RecordPanelController(
      pasteTargetProvider: { target },
      pasteTargetRestorer: { restoredTarget in
        await probe.restore(restoredTarget, thenCurrentTarget: target)
        await restoreGate.hold()
        return true
      }
    )

    controller.useSelectedItem(
      { actionTarget in await probe.recordAction(actionTarget) },
      onAbort: { await probe.recordAbort() }
    )
    await restoreGate.waitUntilStarted()

    controller.useSelectedItem(
      { actionTarget in await probe.recordAction(actionTarget) },
      onAbort: { await probe.recordAbort() }
    )
    let shutdownTask = Task { @MainActor in
      await controller.shutdown()
    }
    while !controller.isShutdown {
      await Task.yield()
    }
    await restoreGate.release()
    await shutdownTask.value
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertEqual(result.restoredTargets, [target])
    XCTAssertTrue(result.actionTargets.isEmpty)
    XCTAssertEqual(result.abortCount, 2)
  }

  func testReservedPasteRejectsASecondSubmissionAndSettlesBothExactlyOnce() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let owner = RecordPanelPasteTaskOwner()
    let firstReservation = try XCTUnwrap(
      owner.reserve(
        prepare: { true },
        action: { await probe.recordAction(target) },
        onAbort: { await probe.recordAbort() }
      )
    )

    XCTAssertNil(
      owner.reserve(
        prepare: { true },
        action: { await probe.recordAction(target) },
        onAbort: { await probe.recordAbort() }
      )
    )
    owner.start(firstReservation)
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertEqual(result.actionTargets, [target])
    XCTAssertEqual(result.abortCount, 1)
    await owner.shutdown()
  }

  func testShutdownAbortsAnAnimationWindowReservationExactlyOnce() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let owner = RecordPanelPasteTaskOwner()
    let reservation = try XCTUnwrap(
      owner.reserve(
        prepare: { true },
        action: { await probe.recordAction(target) },
        onAbort: { await probe.recordAbort() }
      )
    )

    await owner.shutdown()
    owner.start(reservation)
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertTrue(result.actionTargets.isEmpty)
    XCTAssertEqual(result.abortCount, 1)
  }

  func testShutdownWaitsForAnActionThatAlreadyStarted() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let probe = RecordPanelPasteProbe()
    let actionGate = RecordPanelOperationGate()
    let owner = RecordPanelPasteTaskOwner()
    let reservation = try XCTUnwrap(
      owner.reserve(
        prepare: { true },
        action: {
          await actionGate.hold()
          await probe.recordAction(target)
        },
        onAbort: { await probe.recordAbort() }
      )
    )
    owner.start(reservation)
    await actionGate.waitUntilStarted()

    let shutdownTask = Task { @MainActor in
      await owner.shutdown()
      await probe.recordShutdown()
    }
    for _ in 0..<10 {
      await Task.yield()
    }
    var result = await probe.snapshot()
    XCTAssertEqual(result.shutdownCount, 0)

    await actionGate.release()
    await shutdownTask.value
    result = await probe.snapshot()
    XCTAssertEqual(result.actionTargets, [target])
    XCTAssertEqual(result.abortCount, 0)
    XCTAssertEqual(result.shutdownCount, 1)
  }

  func testDigitShortcutPolicyMapsMainKeyboardDigitsInOrder() {
    // ANSI key codes for 1...9 are not contiguous: 5/6 are swapped, 8 is 28.
    let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
    for (index, keyCode) in digitKeyCodes.enumerated() {
      XCTAssertEqual(
        RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: keyCode, modifierFlags: .command),
        index,
        "keyCode \(keyCode)"
      )
    }
  }

  func testDigitShortcutPolicyRejectsModifiedAndNonDigitKeys() {
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 18, modifierFlags: []))
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 18, modifierFlags: .shift))
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 18, modifierFlags: .option))
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 18, modifierFlags: .control))
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 24, modifierFlags: []))  // =
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 29, modifierFlags: []))  // 0
    XCTAssertNil(RecordPanelDigitShortcutPolicy.visibleRecordIndex(keyCode: 83, modifierFlags: []))  // numpad 1
  }

  func testDigitSelectionDeliversVisibleRecordThroughTheLockedTarget() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let store = RecordStore()
    let projection = try await store.ingest(
      RecordDraft(
        payload: .text("digit deliverable"),
        provenance: RecordProvenance(source: RecordSourceIdentity(kind: .user))
      ),
      into: [RecordCollection.inboxID]
    )
    let workspace = RecordWorkspaceModel(store: store)
    await workspace.refresh()
    let probe = RecordPanelDeliveryProbe()
    let controller = RecordPanelController(
      pasteTargetProvider: { target },
      pasteTargetRestorer: { _ in true },
      reduceMotionProvider: { true }
    )

    controller.show(
      model: makeModel(recordWorkspace: workspace),
      deliverSelection: { subject, actionTarget in
        await probe.record(subject, target: actionTarget)
        return .delivered
      },
      onDeliveryAbort: {}
    )
    for _ in 0..<100 where controller.quickPanelModel?.results.isEmpty != false {
      try await Task.sleep(for: .milliseconds(10))
    }
    let handler = try XCTUnwrap(controller.digitSelectionHandler)

    // Only one visible record: index 1 is out of bounds and consumed nothing.
    XCTAssertFalse(handler(1))
    XCTAssertTrue(handler(0))
    await waitForPasteWork()

    let result = await probe.snapshot()
    XCTAssertEqual(result.subjects.map(\.recordID), [projection.id])
    XCTAssertEqual(result.targets, [target])
    await controller.shutdown()
  }

  func testReopenedNativeSearchFieldDeliversFromTheCurrentWorkspaceAndCallback() async throws {
    let target = try makeTarget(processIdentifier: 42, bundleIdentifier: "com.example.Editor")
    let controller = RecordPanelController(
      pasteTargetProvider: { target }, pasteTargetRestorer: { _ in true }, reduceMotionProvider: { true })
    let existingWindowNumbers = Set(NSApplication.shared.windows.map(\.windowNumber))
    func searchField(in view: NSView) -> NSSearchField? {
      if let field = view as? NSSearchField { return field }
      return view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }
    for index in 0..<2 {
      let store = RecordStore()
      let record = try await store.ingest(
        .init(payload: .text("workspace \(index)"), provenance: .init(source: .init(kind: .user))), into: [RecordCollection.inboxID])
      let workspace = RecordWorkspaceModel(store: store)
      await workspace.refresh()
      let model = makeModel(recordWorkspace: workspace)
      for _ in 0..<2 {
        let probe = RecordPanelDeliveryProbe()
        controller.show(
          model: model,
          deliverSelection: { subject, actionTarget in
            await probe.record(subject, target: actionTarget)
            return .delivered
          }, onDeliveryAbort: {})
        let window = try XCTUnwrap(
          NSApp.windows.first {
            $0.identifier?.rawValue == "record-panel.page" && $0.isVisible && !existingWindowNumbers.contains($0.windowNumber)
          })
        window.contentView?.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while controller.quickPanelModel?.results.first?.id != record.id, ContinuousClock.now < deadline {
          await Task.yield()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(searchField(in: XCTUnwrap(window.contentView)))
        XCTAssertEqual(field.stringValue, "")
        let event = try XCTUnwrap(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "1",
            charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18))
        XCTAssertTrue(field.performKeyEquivalent(with: event))
        await waitForPasteWork()
        let result = await probe.snapshot()
        XCTAssertEqual(result.subjects.map(\.recordID), [record.id])
        XCTAssertEqual(result.targets, [target])
        controller.quickPanelModel?.setSearchText("old visit query")
        controller.dismiss()
      }
      await workspace.shutdown()
    }
    await controller.shutdown()
  }

  func testWarmPanelReadyToSearchWithTenThousandRecords() async throws {
    guard ProcessInfo.processInfo.environment["RILL_RECORD_STRESS"] == "1" else {
      throw XCTSkip("Set RILL_RECORD_STRESS=1 to validate native panel presentation with 10,000 summaries.")
    }
    _ = try await panelPresentationSamples(warmupCount: 0, sampleCount: 3)
  }

  func testBenchmarkWarmPanelPresentation() async throws {
    guard let output = ProcessInfo.processInfo.environment["RILL_PANEL_BENCHMARK_OUTPUT"] else {
      throw XCTSkip("Run mise exec -- scripts/build_benchmarks.sh panel to measure Release panel presentation.")
    }
    #if DEBUG
      XCTFail("Panel latency must be measured with a Release build.")
    #else
      guard try await requireInteractiveDesktop() else { return }
      let warmupCount = 10
      let samples = try await panelPresentationSamples(warmupCount: warmupCount, sampleCount: 100)
      guard try await requireInteractiveDesktop() else { return }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(PanelPresentationMeasurements(warmupCount: warmupCount, samples: samples))
        .write(to: URL(fileURLWithPath: output), options: .atomic)
      let ready = samples.map(\.readyMilliseconds).sorted()
      print("RECORD_PANEL_BENCHMARK samples=\(samples.count) warmup=\(warmupCount) ready_p50_ms=\(ready[49]) ready_p95_ms=\(ready[94])")
    #endif
  }

  private struct PanelPresentationSample: Encodable {
    let showMilliseconds: Double
    let layoutMilliseconds: Double
    let readyMilliseconds: Double
  }

  private struct PanelPresentationMeasurements: Encodable {
    let warmupCount: Int
    let samples: [PanelPresentationSample]
  }

  private func panelPresentationSamples(warmupCount: Int, sampleCount: Int) async throws -> [PanelPresentationSample] {
    let store = RecordStore(persistence: try await LargePanelCatalogFixture.make())
    let workspace = RecordWorkspaceModel(store: store)
    await workspace.refresh()
    let model = makeModel(recordWorkspace: workspace)
    let controller = RecordPanelController(pasteTargetProvider: { nil }, pasteTargetRestorer: { _ in false }, reduceMotionProvider: { true })
    let existingWindowNumbers = Set(NSApplication.shared.windows.map(\.windowNumber))
    var samples: [PanelPresentationSample] = []
    func milliseconds(_ duration: Duration) -> Double {
      let value = duration.components
      return Double(value.seconds) * 1000 + Double(value.attoseconds) / 1e15
    }
    do {
      for iteration in 0..<(warmupCount + sampleCount) {
        let started = ContinuousClock.now
        controller.show(model: model, deliverSelection: { _, _ in .delivered }, onDeliveryAbort: {})
        let shown = ContinuousClock.now
        let window = try XCTUnwrap(
          NSApp.windows.first { $0.identifier?.rawValue == "record-panel.page" && $0.isVisible && !existingWindowNumbers.contains($0.windowNumber) })
        let deadline = started.advanced(by: .seconds(2))
        while controller.quickPanelModel?.results.count != 50, ContinuousClock.now < deadline {
          await waitForMainRunLoopDefaultMode()
        }
        let layoutStarted = ContinuousClock.now
        window.contentView?.layoutSubtreeIfNeeded()
        let ready = ContinuousClock.now
        XCTAssertEqual(controller.quickPanelModel?.results.count, 50)
        XCTAssertTrue(window.firstResponder is NSTextView, "The search field must own keyboard input")
        if iteration >= warmupCount {
          samples.append(
            PanelPresentationSample(
              showMilliseconds: milliseconds(started.duration(to: shown)),
              layoutMilliseconds: milliseconds(layoutStarted.duration(to: ready)),
              readyMilliseconds: milliseconds(started.duration(to: ready))))
        }
        controller.dismiss()
        await waitForMainRunLoopDefaultMode()
      }
    } catch {
      await controller.shutdown()
      await workspace.shutdown()
      throw error
    }
    await controller.shutdown()
    await workspace.shutdown()
    return samples
  }

  private func makeTarget(
    processIdentifier: Int32,
    bundleIdentifier: String
  ) throws -> FocusedApplicationTargetIdentity {
    try XCTUnwrap(
      FocusedApplicationTargetIdentity(
        processIdentifier: processIdentifier,
        bundleIdentifier: bundleIdentifier
      )
    )
  }

  private func makeModel(recordWorkspace: RecordWorkspaceModel) -> AppModel {
    let eventBus = EventBus()
    let resolver = CandidateResolver(eventBus: eventBus)
    let actionRegistry = OutputActionRegistry(actions: [])
    let coordinator = makeTestSessionCoordinator(

      recognizerRegistry: SpeechRecognizerRegistry(recognizers: []),
      transformerRegistry: TextTransformerRegistry(transformers: []),
      actionRegistry: actionRegistry,
      candidateResolver: resolver,
      eventBus: eventBus
    )
    return makeAppModelForTesting(
      workflows: [],
      eventBus: eventBus,
      sessionCoordinator: coordinator,
      outputActionRegistry: actionRegistry,
      recordWorkspace: recordWorkspace,
      candidateResolver: resolver,
      loadsPersistentSettingsOnInitialization: false,
      writeClipboardTextAction: { _ in },
      deliverNextRecordAction: {},
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted),
      refreshPermissionsAction: {},
      requestAccessibilityAction: {},
      requestMicrophoneAction: {},
      openAccessibilitySettingsAction: {},
      openMicrophoneSettingsAction: {}, requestGlobalInputAction: {}, retryGlobalInputAction: {}, workflowLibraryChangedAction: {}
    )
  }

  private func waitForPasteWork() async {
    for _ in 0..<20 {
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

private struct LargePanelCatalogFixture: RecordCatalogPersistenceStore {
  let catalog: RecordCatalogRead
  static func make() async throws -> Self {
    let seed = try await RecordStore().catalogSnapshot()
    let encoder = JSONEncoder()
    var nodes: [RecordCatalogNode] = []
    func append<T: Encodable>(_ kind: RecordCatalogNode.Kind, _ id: String, _ value: T) throws {
      nodes.append(.init(kind: kind, id: id, value: try encoder.encode(value)))
    }
    for collection in seed.collections { try append(.collection, collection.id.description, collection) }
    for rule in seed.captureRules { try append(.captureRule, rule.id.description, rule) }
    for rule in seed.deliveryRules { try append(.deliveryRule, rule.id.description, rule) }
    for buffer in RecordBuffer.defaults {
      nodes.append(.init(kind: .buffer, id: buffer.id.description, value: try encoder.encode(buffer)))
    }
    nodes.append(.init(kind: .bufferClock, id: "input-sequence", value: try encoder.encode(UInt64(1))))
    var order: [RecordID] = []
    var references: [RecordGraphPersistenceBlobReference] = []
    for index in 0..<10_000 {
      let record = Record(
        payload: .text("record"), provenance: .init(source: .init(kind: .systemClipboard)), createdAt: Date(timeIntervalSince1970: Double(index)))
      order.append(record.id)
      try append(.record, record.id.description, RecordHeader(record: record, byteCount: 6))
      try append(.metadata, record.id.description, RecordMetadata(recordID: record.id))
      try append(.activity, record.id.description, RecordActivity(recordID: record.id))
      references.append(.init(blobID: UUID(), recordID: record.id, kind: .text, byteCount: 6))
    }
    return Self(
      catalog: .init(
        revision: 1, manifest: .init(nextMembershipOrdinal: 1, recordOrder: order.reversed(), collectionOrder: seed.collections.map(\.id)), nodes: nodes,
        references: references))
  }
  func loadRecordCatalog() async throws -> RecordCatalogRead? { catalog }
  func loadRecordPayload(_ reference: RecordGraphPersistenceBlobReference) async throws -> Data { Data("record".utf8) }
  func commitRecordCatalog(_ mutation: RecordCatalogMutation) async throws -> Int64 { throw RecordStoreError.persistenceUnavailable }
  func loadRecordGraph() async throws -> RecordGraphPersistenceReadSnapshot { .empty }
  func replaceRecordGraph(with snapshot: RecordGraphPersistenceWriteSnapshot) async throws -> Int64 { throw RecordStoreError.persistenceUnavailable }
}
