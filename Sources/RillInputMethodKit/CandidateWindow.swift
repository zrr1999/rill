import AppKit
import RillInputMethodContracts

@MainActor
final class CandidateWindow {
  private let panel: NSPanel
  private var placement = CandidateWindowPlacement()
  var selected: ((Int) -> Void)?

  init(
    panel: NSPanel = NSPanel(
      contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered,
      defer: false)
  ) {
    self.panel = panel
    panel.level = .popUpMenu
    panel.hasShadow = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
  }

  func show(
    _ snapshot: RimeSession.Snapshot, at caret: @autoclosure () -> NSRect,
    fallbackCaret: (() -> NSRect)? = nil,
    pointerLocation: @autoclosure () -> CGPoint? = nil,
    appearance: InputMethodAppearance = .defaults
  ) {
    guard !snapshot.candidates.isEmpty else {
      hide()
      return
    }
    // Querying the input client can block. Direct input needs no window geometry.
    let position = caret()
    let screens = NSScreen.screens.map {
      CandidateWindowPlacement.Screen(frame: $0.frame, visibleFrame: $0.visibleFrame)
    }
    guard
      let anchor = placement.resolve(
        position, screens: screens, fallbackCaret: fallbackCaret, pointerLocation: pointerLocation())
    else {
      hide()
      return
    }
    let visible = anchor.visibleFrame
    let content = OpaqueCandidateSurface()
    let stack = CandidateStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.edgeInsets = NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)
    let font =
      appearance.fontName.flatMap { NSFont(name: $0, size: appearance.fontSize) }
      ?? .systemFont(ofSize: appearance.fontSize)
    var preferredWidth: CGFloat = 120
    for (index, candidate) in snapshot.candidates.enumerated() {
      let button = NSButton(
        title: appearance.candidateTitle(at: index, text: candidate.text, comment: candidate.comment), target: self,
        action: #selector(choose(_:)))
      button.tag = index
      button.isBordered = false
      button.alignment = .left
      button.font = font
      button.cell?.lineBreakMode = .byTruncatingTail
      button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      let isSelected = index == snapshot.selected
      if isSelected { stack.selectedButton = button }
      button.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
      button.setAccessibilityLabel(
        InputMethodAppearance.defaults.candidateTitle(
          at: index, text: candidate.text, comment: candidate.comment))
      button.setAccessibilitySelected(isSelected)
      button.toolTip = candidate.text
      preferredWidth = max(preferredWidth, button.intrinsicContentSize.width + 18)
      stack.addArrangedSubview(button)
      button.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -18).isActive = true
    }
    stack.translatesAutoresizingMaskIntoConstraints = false
    let width = stack.widthAnchor.constraint(equalToConstant: min(preferredWidth, 560, visible.width - 16))
    width.isActive = true
    let fittingSize = stack.fittingSize
    let size = NSSize(width: fittingSize.width, height: min(fittingSize.height, visible.height - 16))
    let body: NSView
    if fittingSize.height > size.height {
      let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      stack.frame = NSRect(origin: .zero, size: fittingSize)
      scroll.documentView = stack
      width.isActive = false
      stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
      body = scroll
    } else {
      body = stack
    }
    content.addSubview(body)
    body.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      body.topAnchor.constraint(equalTo: content.topAnchor),
      body.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      body.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      body.trailingAnchor.constraint(equalTo: content.trailingAnchor),
    ])
    panel.contentView = content
    panel.setFrame(anchor.frame(for: size), display: true)
    if body is NSScrollView {
      content.layoutSubtreeIfNeeded()
      stack.layoutSubtreeIfNeeded()
      if let selected = stack.selectedButton ?? stack.arrangedSubviews.first {
        selected.scrollToVisible(selected.bounds)
      }
    }
    panel.orderFrontRegardless()
  }

  func hide() {
    if panel.isVisible { panel.orderOut(nil) }
    placement.reset()
  }
  @objc private func choose(_ sender: NSButton) { selected?(sender.tag) }
}

@MainActor
private final class CandidateStackView: NSStackView {
  weak var selectedButton: NSButton?

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let selectedButton else { return }
    // Extend into the stack's margins without shifting the number or reducing the title width.
    let row = convert(selectedButton.bounds, from: selectedButton).insetBy(dx: -5, dy: 0)
    NSColor.selectedContentBackgroundColor.setFill()
    NSBezierPath(roundedRect: row, xRadius: 4, yRadius: 4).fill()
  }
}

@MainActor
private final class OpaqueCandidateSurface: NSView {
  override var isOpaque: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.controlBackgroundColor.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
  }
}
