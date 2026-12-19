import AppKit
import Foundation

private func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("\(message)\n".utf8))
  exit(1)
}

guard CommandLine.arguments.count == 3 else {
  fail("Usage: render_input_method_icon.swift SOURCE.pdf OUTPUT.tiff")
}
guard let image = NSImage(contentsOfFile: CommandLine.arguments[1]) else {
  fail("Cannot read image at \(CommandLine.arguments[1])")
}

let size = NSSize(width: 22, height: 18)
let markSize = NSSize(width: 16, height: 14.4)
let representations = [1, 2].map { scale in
  guard
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: Int(size.width) * scale,
      pixelsHigh: Int(size.height) * scale,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )
  else { fail("Cannot allocate bitmap") }
  bitmap.size = size
  guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { fail("Cannot create graphics context") }
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = context
  NSColor.black.setFill()
  NSBezierPath(
    roundedRect: NSRect(x: 0, y: 1, width: size.width, height: 16),
    xRadius: 4,
    yRadius: 4
  ).fill()
  // Template images use alpha as their mask, so the mark must be a cutout.
  image.draw(
    in: NSRect(
      x: (size.width - markSize.width) / 2,
      y: (size.height - markSize.height) / 2,
      width: markSize.width,
      height: markSize.height
    ),
    from: .zero,
    operation: .destinationOut,
    fraction: 1
  )
  NSGraphicsContext.restoreGraphicsState()
  return bitmap
}
guard
  let data = NSBitmapImageRep.representationOfImageReps(
    in: representations, using: .tiff, properties: [:]
  )
else { fail("Cannot encode TIFF") }
do {
  try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
} catch {
  fail("Cannot write icon: \(error.localizedDescription)")
}
