import AppKit
import RillInputMethodContracts

extension NSScreen: CandidateWindowPlacement.Screen {}

private final class LazyScreen: CandidateWindowPlacement.Screen {
  private let screen: NSScreen
  let frame: CGRect
  private var cachedVisibleFrame: CGRect?

  init(_ screen: NSScreen) {
    self.screen = screen
    self.frame = screen.frame
  }

  var visibleFrame: CGRect {
    if let cachedVisibleFrame { return cachedVisibleFrame }
    let resolved = screen.visibleFrame
    cachedVisibleFrame = resolved
    return resolved
  }
}

@MainActor
final class CandidateWindow {
  private struct RowState {
    var title: String
    var accessibilityLabel: String
    var toolTip: String
    var isSelected: Bool
    var fontGeneration: UInt
    var intrinsicSize: CGSize
  }

  private let panel: NSPanel
  private var placement = CandidateWindowPlacement()
  private var cachedScreens: [LazyScreen]?
  private var defaultObservers: [NSObjectProtocol] = []
  private var workspaceObservers: [NSObjectProtocol] = []
  private var cachedFontName: String?
  private var cachedFontSize: Double = 0
  private var cachedFont: NSFont?
  private var fontGeneration: UInt = 0
  private var rowStates: [RowState] = []
  var isVisible: Bool { panel.isVisible }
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
    defaultObservers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.cachedScreens = nil }
      })
    workspaceObservers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.cachedScreens = nil }
      })
  }

  isolated deinit {
    for observer in defaultObservers { NotificationCenter.default.removeObserver(observer) }
    for observer in workspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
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
    let screens =
      cachedScreens
      ?? {
        let current = NSScreen.screens.map(LazyScreen.init)
        cachedScreens = current
        return current
      }()
    guard
      let anchor = placement.resolve(
        position, screens: screens, fallbackCaret: fallbackCaret, pointerLocation: pointerLocation())
    else {
      hide()
      return
    }
    let visible = anchor.visibleFrame
    let fittingSize = updateRows(snapshot, appearance: appearance, in: visible)
    let size = NSSize(width: fittingSize.width, height: min(fittingSize.height, visible.height - 16))
    let scrolls = fittingSize.height > size.height
    // Keep the existing rows and constraints while the presentation mode is unchanged.
    let isScrolling = stack.enclosingScrollView != nil
    if stack.superview == nil || isScrolling != scrolls {
      install(size: size, scrolls: scrolls)
    }
    if scrolls && stack.frame.size != fittingSize { stack.setFrameSize(fittingSize) }
    let previousFrame = panel.frame
    let frame = anchor.frame(for: size)
    let sizeChanged = previousFrame.size != frame.size
    if previousFrame != frame {
      panel.setFrame(frame, display: false)
      if sizeChanged {
        panel.contentView?.needsDisplay = true
        panel.invalidateShadow()
      }
    } else if !panel.isVisible {
      panel.contentView?.needsDisplay = true
    }
    if scrolls {
      panel.contentView?.layoutSubtreeIfNeeded()
      stack.layoutSubtreeIfNeeded()
      if let selected = stack.selectedButton ?? stack.arrangedSubviews.first {
        selected.scrollToVisible(selected.bounds)
      }
    }
    if !panel.isVisible { panel.orderFrontRegardless() }
  }

  private lazy var stack: CandidateStackView = {
    let stack = CandidateStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.edgeInsets = NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
  }()

  private func resolvedFont(for appearance: InputMethodAppearance) -> NSFont {
    if let cachedFont, cachedFontName == appearance.fontName, cachedFontSize == appearance.fontSize {
      return cachedFont
    }
    cachedFontName = appearance.fontName
    cachedFontSize = appearance.fontSize
    let font =
      appearance.fontName.flatMap { NSFont(name: $0, size: appearance.fontSize) }
      ?? .systemFont(ofSize: appearance.fontSize)
    cachedFont = font
    fontGeneration &+= 1
    return font
  }

  private func updateRows(
    _ snapshot: RimeSession.Snapshot, appearance: InputMethodAppearance, in visible: NSRect
  ) -> NSSize {
    let font = resolvedFont(for: appearance)
    let usesDefaultLabels =
      appearance.showsNumbers == InputMethodAppearance.defaults.showsNumbers
      && appearance.numberFormat == InputMethodAppearance.defaults.numberFormat
    var preferredWidth: CGFloat = 120
    var totalHeight: CGFloat = 0
    let count = snapshot.candidates.count
    let rows = stack.arrangedSubviews
    var contentChanged = rows.count != count
    if rows.count > count {
      for extra in rows.dropFirst(count) { extra.removeFromSuperview() }
      rowStates.removeSubrange(count..<rowStates.count)
    }
    stack.selectedButton = nil
    for (index, candidate) in snapshot.candidates.enumerated() {
      let title = appearance.candidateTitle(at: index, text: candidate.text, comment: candidate.comment)
      let accessibilityLabel =
        usesDefaultLabels
        ? title
        : InputMethodAppearance.defaults.candidateTitle(
          at: index, text: candidate.text, comment: candidate.comment)
      let isSelected = index == snapshot.selected
      let button: NSButton
      let rowSize: CGSize
      if index < rows.count, let row = rows[index] as? NSButton, index < rowStates.count {
        button = row
        var state = rowStates[index]
        var metricsChanged = false
        if state.title != title {
          button.title = title
          state.title = title
          metricsChanged = true
          contentChanged = true
        }
        if state.fontGeneration != fontGeneration {
          button.font = font
          state.fontGeneration = fontGeneration
          metricsChanged = true
          contentChanged = true
        }
        if state.isSelected != isSelected {
          button.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
          button.setAccessibilitySelected(isSelected)
          state.isSelected = isSelected
          contentChanged = true
        }
        if state.accessibilityLabel != accessibilityLabel {
          button.setAccessibilityLabel(accessibilityLabel)
          state.accessibilityLabel = accessibilityLabel
        }
        if state.toolTip != candidate.text {
          button.toolTip = candidate.text
          state.toolTip = candidate.text
        }
        if metricsChanged {
          state.intrinsicSize = button.intrinsicContentSize
        }
        rowStates[index] = state
        rowSize = state.intrinsicSize
      } else {
        button = NSButton(title: title, target: self, action: #selector(choose(_:)))
        button.tag = index
        button.isBordered = false
        button.alignment = .left
        button.cell?.lineBreakMode = .byTruncatingTail
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.font = font
        button.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilitySelected(isSelected)
        button.toolTip = candidate.text
        stack.addArrangedSubview(button)
        button.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -18).isActive = true
        rowSize = button.intrinsicContentSize
        rowStates.append(
          RowState(
            title: title, accessibilityLabel: accessibilityLabel, toolTip: candidate.text,
            isSelected: isSelected, fontGeneration: fontGeneration, intrinsicSize: rowSize))
        contentChanged = true
      }
      if isSelected { stack.selectedButton = button }
      preferredWidth = max(preferredWidth, rowSize.width + 18)
      totalHeight += rowSize.height
    }
    if contentChanged { stack.needsDisplay = true }
    let spacing = CGFloat(max(0, count - 1)) * stack.spacing
    let fittingHeight = stack.edgeInsets.top + stack.edgeInsets.bottom + totalHeight + spacing
    return NSSize(width: min(preferredWidth, 560, visible.width - 16), height: fittingHeight)
  }

  private func install(size: NSSize, scrolls: Bool) {
    stack.removeFromSuperview()
    let content = OpaqueCandidateSurface()
    let body: NSView
    if scrolls {
      let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      scroll.documentView = stack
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
  }

  func hide() {
    if panel.isVisible { panel.orderOut(nil) }
    placement.reset()
    cachedScreens = nil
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
