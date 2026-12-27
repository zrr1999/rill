import AppKit
import ApplicationServices
import ImageIO
import RillCore
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
public final class ScreenContextCapture: ScreenContextCapturing {
  public init() {}

  public static var hasPermission: Bool { DisplayCapture.hasPermission }

  @discardableResult
  public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

  public func capture(focus: FocusSnapshot, excludingApplications: Set<String>) async throws -> CorrectionReferenceImage {
    try Task.checkCancellation()
    let capture = DisplayCapture(excludingApplications)
    guard !focus.secureInput, let pid = focus.processIdentifier, pid != ProcessInfo.processInfo.processIdentifier,
      focus.bundleIdentifier.map(capture.isSensitive) != true,
      DisplayCapture.isAvailable, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    else { throw ContextCorrectionError.invalidReference }
    do {
      let image = try await capture.image(
        displayID: {
          let displayID = await Self.inputDisplay(processIdentifier: pid)
          guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
          return displayID
        },
        configuration: { display, _ in
          try Self.referenceConfiguration(width: display.width, height: display.height)
        })
      return try await Self.encode(image)
    } catch DisplayCapture.Failure.unavailable {
      throw ContextCorrectionError.invalidReference
    }
  }

  static func referenceConfiguration(width: Int, height: Int) throws -> SCStreamConfiguration {
    guard width > 0, height > 0 else { throw ContextCorrectionError.invalidReference }
    let scale = min(1, 2_560 / Double(max(width, height)))
    return DisplayCapture.configuration(
      width: max(1, Int(Double(width) * scale)), height: max(1, Int(Double(height) * scale)))
  }

  @concurrent nonisolated static func inputDisplay(processIdentifier: Int32) async -> CGDirectDisplayID? {
    let application = AXUIElementCreateApplication(processIdentifier)
    AXUIElementSetMessagingTimeout(application, 0.04)
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
      let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
    else { return nil }
    let element = unsafeDowncast(focused, to: AXUIElement.self)
    AXUIElementSetMessagingTimeout(element, 0.04)
    var position: CFTypeRef?
    var size: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
      AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
      let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
    else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &point),
      AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &dimensions),
      dimensions.width > 0, dimensions.height > 0
    else { return nil }
    let center = CGPoint(x: point.x + dimensions.width / 2, y: point.y + dimensions.height / 2)
    var display: CGDirectDisplayID = 0
    var count: UInt32 = 0
    guard CGGetDisplaysWithPoint(center, 1, &display, &count) == .success, count == 1 else { return nil }
    return display
  }

  @concurrent nonisolated static func encode(_ image: CGImage) async throws -> CorrectionReferenceImage {
    for quality in [0.85, 0.7, 0.55, 0.4] {
      try Task.checkCancellation()
      let bytes = NSMutableData()
      guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ContextCorrectionError.invalidReference
      }
      CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
      guard CGImageDestinationFinalize(encoder) else { throw ContextCorrectionError.invalidReference }
      if bytes.length <= 2 * 1_024 * 1_024 {
        return try CorrectionReferenceImage(jpeg: bytes as Data, width: image.width, height: image.height)
      }
    }
    throw ContextCorrectionError.invalidReference
  }
}
