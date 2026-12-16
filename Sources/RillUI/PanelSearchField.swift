import AppKit
import SwiftUI

struct PanelSearchField: NSViewRepresentable {
  @Binding var text: String
  let placeholder: String
  var identifier = "records.quick-search"
  var controlSize: NSControl.ControlSize = .small
  let onMove: (Int) -> Void
  let onSubmit: () -> Void
  let onDigit: (Int) -> Void
  let onCancel: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeNSView(context: Context) -> SearchField {
    let field = SearchField()
    field.delegate = context.coordinator
    field.placeholderString = placeholder
    field.sendsSearchStringImmediately = true
    field.drawsBackground = false
    field.controlSize = controlSize
    field.font = .preferredFont(forTextStyle: controlSize == .large ? .title3 : .callout)
    field.onDigit = onDigit
    field.setAccessibilityIdentifier(identifier)
    field.setAccessibilityLabel(placeholder)
    return field
  }
  func updateNSView(_ field: SearchField, context: Context) {
    context.coordinator.parent = self
    field.isEnabled = context.environment.isEnabled
    if field.stringValue != text { field.stringValue = text }
    field.placeholderString = placeholder
    field.font = .preferredFont(forTextStyle: controlSize == .large ? .title3 : .callout)
    field.setAccessibilityLabel(placeholder)
    field.onDigit = onDigit
  }
  final class SearchField: NSSearchField {
    var onDigit: ((Int) -> Void)?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { window.makeFirstResponder(self) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      if (currentEditor() as? NSTextView)?.hasMarkedText() != true,
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
        let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit)
      {
        onDigit?(digit - 1)
        return true
      }
      return super.performKeyEquivalent(with: event)
    }
  }
  final class Coordinator: NSObject, NSSearchFieldDelegate {
    var parent: PanelSearchField
    init(_ parent: PanelSearchField) { self.parent = parent }
    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSSearchField else { return }
      parent.text = field.stringValue
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      guard !textView.hasMarkedText() else { return false }
      switch selector {
      case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
      case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
      case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
      case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
      default: return false
      }
      return true
    }
  }
}
