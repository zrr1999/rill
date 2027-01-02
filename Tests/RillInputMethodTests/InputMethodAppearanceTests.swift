import AppKit
import RillInputMethodContracts
import RillInputMethodIPC
import Testing

@testable import RillInputMethodKit

struct InputMethodAppearanceTests {
  @Test @MainActor func opaqueHighlightFollowsTheSelectedCandidateInBothAppearances() throws {
    let application = NSApplication.shared
    let existing = Set(application.windows.map(\.windowNumber))
    let candidates = CandidateWindow()
    defer { candidates.hide() }
    let screen = try #require(NSScreen.screens.first)
    let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
    let choices = ["输入法", "输入", "输入框"].map { RimeSession.Candidate(text: $0, comment: "") }
    for selected in 0...1 {
      candidates.show(.init(preedit: "shuru", caretUTF16: 5, candidates: choices, selected: selected), at: caret)
      let panel = try #require(application.windows.first { !existing.contains($0.windowNumber) && $0.isVisible })
      let view = try #require(panel.contentView)
      let stack = try #require(view.subviews.first as? NSStackView)
      let rows = stack.arrangedSubviews.compactMap { $0 as? NSButton }
      try #require(rows.count == choices.count)
      for name: NSAppearance.Name in [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
        panel.appearance = NSAppearance(named: name)
        let image = try render(panel, named: "candidate-panel-\(name.rawValue)-\(selected)")
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        for (index, row) in rows.enumerated() {
          let frame = view.convert(row.bounds, from: row)
          let y = Int((view.bounds.maxY - frame.midY) * scale)
          // Compare the panel margin with the highlight before the number and after the short title.
          let panelColor = try #require(image.colorAt(x: Int(scale), y: y))
          let leading = try #require(image.colorAt(x: Int((frame.minX - 2) * scale), y: y))
          let trailing = try #require(image.colorAt(x: Int((frame.maxX - 2) * scale), y: y))
          #expect(panelColor.alphaComponent == 1)
          #expect(leading.alphaComponent == 1)
          #expect(leading == trailing)
          #expect((leading != panelColor) == (index == selected))
          #expect(row.contentTintColor == (index == selected ? NSColor.alternateSelectedControlTextColor : .labelColor))
        }
      }
    }
  }

  @Test @MainActor func oversizedCandidatesScrollAndKeepTheSelectedRowVisible() throws {
    let application = NSApplication.shared
    let existing = Set(application.windows.map(\.windowNumber))
    let candidates = CandidateWindow()
    defer { candidates.hide() }
    let screen = try #require(NSScreen.screens.first)
    let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
    var appearance = InputMethodAppearance.defaults
    appearance.fontName = "Zapfino"
    appearance.fontSize = 48
    _ = try #require(NSFont(name: "Zapfino", size: 48))
    let small = RimeSession.Snapshot(
      preedit: "hao", caretUTF16: 3, candidates: [.init(text: "好", comment: "")], selected: 0)
    candidates.show(small, at: caret)
    let panel = try #require(application.windows.first { !existing.contains($0.windowNumber) && $0.isVisible })
    let original = panel.frame
    let count = max(6, Int(screen.visibleFrame.height / appearance.fontSize) + 1)
    for index in (0..<count).reversed() {
      let snapshot = RimeSession.Snapshot(
        preedit: "hello", caretUTF16: 5,
        candidates: (0..<count).map { .init(text: "Candidate \($0 + 1)", comment: "候选词") }, selected: index)
      candidates.show(snapshot, at: caret, appearance: appearance)
      #expect(screen.visibleFrame.contains(panel.frame))
      let scroll = try #require(panel.contentView?.subviews.first as? NSScrollView)
      let stack = try #require(scroll.documentView as? NSStackView)
      #expect(stack.frame.height > scroll.contentSize.height)
      let button = try #require(stack.arrangedSubviews[index] as? NSButton)
      for style in [NSScroller.Style.legacy, .overlay] {
        scroll.scrollerStyle = style
        scroll.tile()
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(scroll.documentVisibleRect.contains(button.frame))
      }
      let rows = stack.arrangedSubviews.compactMap { $0 as? NSButton }
      #expect(rows.count == count)
      #expect(rows.filter { $0.isAccessibilitySelected() }.map(\.tag) == [index])
      var selected: Int?
      candidates.selected = { selected = $0 }
      button.performClick(nil)
      #expect(selected == index)
    }
    candidates.show(small, at: caret)
    let stack = try #require(panel.contentView?.subviews.first as? NSStackView)
    #expect(stack.arrangedSubviews.count == 1)
    #expect((stack.arrangedSubviews.first as? NSButton)?.title == "1  好")
    #expect(panel.frame == original)
  }

  @Test @MainActor func nativeCandidatesApplyFontsAndKeepAccessibleNumbersWhenHidden() throws {
    let application = NSApplication.shared
    let existing = Set(application.windows.map(\.windowNumber))
    let candidates = CandidateWindow()
    defer { candidates.hide() }
    let snapshot = RimeSession.Snapshot(
      preedit: "nihao", caretUTF16: 5,
      candidates: [.init(text: "你好", comment: ""), .init(text: "拟好", comment: "ni hao")], selected: 0)
    let screen = try #require(NSScreen.screens.first)
    let caret = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 0, height: 22)
    var appearance = InputMethodAppearance.defaults
    appearance.showsNumbers = false
    appearance.fontName = "Helvetica-Bold"
    appearance.fontSize = 28
    candidates.show(snapshot, at: caret, appearance: appearance)
    let panel = try #require(application.windows.first { !existing.contains($0.windowNumber) && $0.isVisible })
    let stack = try #require(panel.contentView?.subviews.first as? NSStackView)
    let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
    #expect(buttons.map(\.title) == ["你好", "拟好  ni hao"])
    #expect(buttons.first?.font?.fontName == appearance.fontName)
    #expect(buttons.first?.font?.pointSize == 28)
    #expect(buttons.first?.accessibilityLabel() == "1  你好")
    #expect(buttons.first?.isAccessibilitySelected() == true)
    var selected: Int?
    candidates.selected = { selected = $0 }
    buttons.last?.performClick(nil)
    #expect(selected == 1)
    if ProcessInfo.processInfo.environment["RILL_UI_SNAPSHOT_DIR"] != nil {
      _ = try render(panel, named: "candidate-panel-custom-font")
    }
  }

  @MainActor private func render(_ panel: NSWindow, named name: String) throws -> NSBitmapImageRep {
    let view = try #require(panel.contentView)
    panel.layoutIfNeeded()
    view.layoutSubtreeIfNeeded()
    let representation = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    panel.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: representation) }
    if let directory = ProcessInfo.processInfo.environment["RILL_UI_SNAPSHOT_DIR"] {
      let output = URL(fileURLWithPath: directory, isDirectory: true)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      try #require(representation.representation(using: .png, properties: [:]))
        .write(to: output.appendingPathComponent("\(name).png"))
    }
    return representation
  }

  @Test func savedAppearanceSurvivesNewReadersAndInvalidEdits() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("appearance.json")
    let store = InputMethodAppearanceStore(file: file)
    #expect(try store.load() == .defaults)
    var appearance = InputMethodAppearance.defaults
    appearance.numberFormat = "{n}."
    appearance.fontName = "Helvetica-Bold"
    appearance.fontSize = 28
    try store.save(appearance)
    #expect(try InputMethodAppearanceStore(file: file).load() == appearance)
    var invalid = appearance
    invalid.numberFormat = "no placeholder"
    #expect(throws: InputMethodAppearance.ValidationError.numberFormat) { try store.save(invalid) }
    #expect(try store.load() == appearance)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("InputMethod").path))
  }

  @Test func corruptOrFutureConfigurationIsReported() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("appearance.json")
    let store = InputMethodAppearanceStore(file: file)
    try Data("invalid".utf8).write(to: file)
    #expect(throws: (any Error).self) { try store.load() }
    var future = InputMethodAppearance.defaults
    future.version = 99
    try JSONEncoder().encode(future).write(to: file)
    #expect(throws: InputMethodAppearance.ValidationError.unsupportedVersion) { try store.load() }
  }

  @Test @MainActor func observerSkipsUnchangedFilesAndReloadsReplacementsAndDeletions() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("appearance.json")
    let store = InputMethodAppearanceStore(file: file)
    let observer = InputMethodAppearanceObserver(store: store)
    #expect(observer.appearance == .defaults)

    var custom = InputMethodAppearance.defaults
    custom.fontSize = 26
    custom.showsNumbers = false
    try store.save(custom)
    observer.reload()
    #expect(observer.appearance == custom)

    observer.reload()
    #expect(observer.appearance == custom)

    try FileManager.default.removeItem(at: file)
    observer.reload()
    #expect(observer.appearance == .defaults)
  }
}
