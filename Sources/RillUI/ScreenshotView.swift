import AppKit
import SwiftUI

package enum ScreenshotCommand: Equatable {
  case select(CGRect)
  case entireScreen, cancel, retake, copy, save, selectWeb
}

package struct ScreenshotView: View {
  package enum Phase: Equatable {
    case selecting, preview, exporting, retry
  }

  package enum WebSelection: Equatable {
    case hidden, offered, connecting, unavailable
  }

  let webSelection: WebSelection
  let image: CGImage
  let phase: Phase
  let language: AppLanguage
  let perform: (ScreenshotCommand) -> Void
  @GestureState private var selection: CGRect?

  package init(
    image: CGImage, phase: Phase, language: AppLanguage, webSelection: WebSelection = .hidden,
    perform: @escaping (ScreenshotCommand) -> Void
  ) {
    self.webSelection = webSelection
    self.image = image
    self.phase = phase
    self.language = language
    self.perform = perform
  }

  private func text(_ key: L10n.InterfaceKey) -> String {
    L10n.text(key, language: language)
  }

  package var body: some View {
    GeometryReader { proxy in
      if phase == .selecting {
        ZStack(alignment: .bottom) {
          canvas(size: proxy.size)
            .allowsHitTesting(webSelection != .connecting)
          if selection == nil {
            HStack(spacing: RillSpacing.card) {
              if webSelection == .connecting {
                ProgressView().controlSize(.small)
                Text(text(.screenshotConnecting))
              } else {
                Text(text(.screenshotSelect)).font(.callout)
                if webSelection != .hidden {
                  Divider().frame(height: 18)
                  Text(text(webSelection == .offered ? .screenshotWeb : .screenshotWebRetry))
                    .font(.callout.weight(.medium))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { perform(.selectWeb) }
                }
                Button(text(.screenshotScreen)) { perform(.entireScreen) }
                  .keyboardShortcut(.space, modifiers: [])
              }
              cancelButton
            }
            .modifier(ScreenshotControls())
            .padding(.bottom, RillSpacing.page)
          }
        }
      } else {
        VStack(spacing: RillSpacing.panel) {
          Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .accessibilityElement()
            .accessibilityLabel(text(.screenshotPreview))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
          if phase == .retry {
            Text(text(.screenshotOutputFailed)).foregroundStyle(.red)
          }
          HStack(spacing: RillSpacing.row) {
            if phase == .exporting {
              ProgressView().controlSize(.small)
              Text(text(.screenshotWorking))
            } else {
              Text(dimensions(CGSize(width: image.width, height: image.height)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, RillSpacing.row)
              Button(text(.screenshotRetake)) { perform(.retake) }
              Button(text(.screenshotSave)) { perform(.save) }
                .keyboardShortcut("s")
              Button(text(.copy)) { perform(.copy) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
            }
            cancelButton
          }
          .modifier(ScreenshotControls())
        }
        .padding(RillSpacing.page)
        .background(Color(nsColor: .windowBackgroundColor))
      }
    }
    .environment(\.locale, language.formattingLocale)
  }

  private var cancelButton: some View {
    Button(text(.screenshotCancel)) { perform(.cancel) }
      .keyboardShortcut(.cancelAction)
  }

  private func dimensions(_ size: CGSize) -> String {
    "\(Int(size.width)) × \(Int(size.height))"
  }

  private func canvas(size: CGSize) -> some View {
    let bounds = CGRect(origin: .zero, size: size)
    return ZStack(alignment: .topLeading) {
      Image(decorative: image, scale: 1)
        .resizable()
        .frame(width: size.width, height: size.height)
      Path { path in
        path.addRect(bounds)
        if let selection { path.addRect(selection) }
      }
      .fill(.black.opacity(0.44), style: FillStyle(eoFill: true))
      if let selection {
        Rectangle().stroke(.white, lineWidth: 2)
          .overlay(Rectangle().stroke(.black, lineWidth: 1).padding(-1))
          .frame(width: selection.width, height: selection.height)
          .offset(x: selection.minX, y: selection.minY)
        Text(dimensions(Self.pixels(selection, within: size, image: image).size))
          .font(.caption.monospacedDigit().weight(.medium))
          .padding(.horizontal, RillSpacing.row)
          .padding(.vertical, RillSpacing.compact)
          .background(.regularMaterial, in: Capsule())
          .position(x: min(max(selection.midX, 68), size.width - 68), y: selection.minY > 40 ? selection.minY - 20 : 20)
      }
    }
    .contentShape(Rectangle())
    .gesture(
      DragGesture(minimumDistance: 1)
        .updating($selection) { value, state, _ in
          state = Self.rectangle(value, in: bounds)
        }
        .onEnded { value in
          let area = Self.rectangle(value, in: bounds)
          guard area.width >= 2, area.height >= 2 else { return }
          perform(.select(Self.pixels(area, within: size, image: image)))
        }
    )
  }

  private static func rectangle(_ drag: DragGesture.Value, in bounds: CGRect) -> CGRect {
    CGRect(origin: drag.startLocation, size: drag.translation).standardized.intersection(bounds)
  }

  // SwiftUI's local origin and the captured bitmap both start at the top left.
  static func pixels(_ area: CGRect, within size: CGSize, image: CGImage) -> CGRect {
    guard size.width > 0, size.height > 0 else { return .zero }
    let pixels = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let transform = CGAffineTransform(scaleX: pixels.width / size.width, y: pixels.height / size.height)
    return area.applying(transform).integral.intersection(pixels)
  }
}

private struct ScreenshotControls: ViewModifier {
  func body(content: Content) -> some View {
    content
      .buttonStyle(.glass)
      .controlSize(.large)
      .padding(RillSpacing.row)
      .rillGlass(in: Capsule())
  }
}
