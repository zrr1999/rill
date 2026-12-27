import AppKit
import SwiftUI
import XCTest
@testable import RillUI

@MainActor
final class ScreenshotRenderTests: XCTestCase {
  func testRenderScreenshotSelectionAndPreview() async throws {
    guard let directory = ProcessInfo.processInfo.environment["RILL_UI_SNAPSHOT_DIR"] else {
      throw XCTSkip("Set RILL_UI_SNAPSHOT_DIR for screenshot evidence.")
    }
    let output = URL(filePath: directory)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let model = makeHarness().model
    await model.waitForInitialVoiceConfiguration()
    for dark in [false, true] {
      let language: AppLanguage = dark ? .simplifiedChinese : .english
      let suffix = dark ? "zh-Hans-dark" : "en-light"
      model.applyLanguage(language)
      if dark { model.setScreenshotShortcut(.init(keyCode: 1, modifiers: [.option, .command])) }

      func render(_ scene: String, _ content: some View, size: CGSize) async throws {
        let original = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { NSApplication.shared.appearance = original }
        let window = NSWindow(
          contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSApplication.shared.appearance
        let view = NSHostingView(
          rootView: content.environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, true)
            .environment(\.locale, language.formattingLocale))
        view.sizingOptions = []
        window.contentView = view
        view.frame = NSRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        for _ in 0..<4 { await waitForMainRunLoopDefaultMode() }
        view.layoutSubtreeIfNeeded()
        let url = output.appending(path: "screenshot-\(scene)-\(suffix).png")
        if ProcessInfo.processInfo.environment["RILL_UI_COMPOSITOR_CAPTURE"] == "1" {
          // A bitmap cache omits glass. Let the test window settle behind the user's apps.
          window.orderBack(nil)
          try await Task.sleep(for: .milliseconds(450))
          try await captureNativeWindow(window, to: url)
          return
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        window.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
      }

      try await render(
        "settings", SettingsView(model: model, pane: .input).defaultScrollAnchor(.bottom),
        size: CGSize(width: 660, height: 520))

      // The screenshot content is synthetic even when capturing the native test window.
      let size = CGSize(width: 960, height: 560)
      let page = VStack(alignment: .leading, spacing: 16) {
        Text(dark ? "坐标转换" : "Coordinate conversion").font(.title.weight(.semibold))
        Text(dark ? "把选区从屏幕点转换成图像像素。" : "Convert the selection from screen points to image pixels.")
        Text("let scale = image.width / screen.width\nlet width = selection.width * scale")
          .font(.system(.title3, design: .monospaced)).lineSpacing(6)
          .padding(20).frame(maxWidth: .infinity, alignment: .leading)
          .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
      }
      .padding(36).frame(width: 584)
      .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 20))
      .frame(width: size.width, height: size.height)
      .background(LinearGradient(colors: [.teal, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
      .environment(\.colorScheme, dark ? .dark : .light)
      let renderer = ImageRenderer(content: page)
      renderer.scale = 2
      let image = try XCTUnwrap(renderer.cgImage)
      let crop = ScreenshotView.pixels(CGRect(x: 150, y: 120, width: 660, height: 320), within: size, image: image)
      let preview = try XCTUnwrap(image.cropping(to: crop))
      try await render("select", ScreenshotView(image: image, phase: .selecting, language: language) { _ in }, size: size)
      try await render(
        "weft", ScreenshotView(image: image, phase: .selecting, language: language, webSelection: .offered) { _ in }, size: size)
      try await render(
        "weft-retry", ScreenshotView(image: image, phase: .selecting, language: language, webSelection: .unavailable) { _ in }, size: size)
      try await render("preview", ScreenshotView(image: preview, phase: .preview, language: language) { _ in }, size: size)
    }
    await model.recordWorkspace.shutdown()
  }
}
