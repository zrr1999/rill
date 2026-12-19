import AppKit
import Testing

struct InputSourceBadgeTests {
  @Test func everyBadgeResolutionUsesAMonochromeMaskWithACutout() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/AppIcon/RillInputMethodTemplate.tiff")
    let images = NSBitmapImageRep.imageReps(with: try Data(contentsOf: url)).compactMap { $0 as? NSBitmapImageRep }
    #expect(Set(images.map(\.pixelsWide)) == [22, 44])
    for image in images {
      let scale = image.pixelsWide / 22
      #expect(image.pixelsHigh == 18 * scale)
      #expect(image.size == NSSize(width: 22, height: 18))
      var hasOpaqueCenter = false
      var hasCutout = false
      for y in 0..<image.pixelsHigh {
        for x in 0..<image.pixelsWide {
          let pixel = try #require(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
          if y < scale || y >= image.pixelsHigh - scale { #expect(pixel.alphaComponent == 0) }
          if pixel.alphaComponent > 0 {
            #expect(max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) == 0)
          }
          if (4 * scale..<18 * scale).contains(x), (4 * scale..<14 * scale).contains(y) {
            hasOpaqueCenter = hasOpaqueCenter || pixel.alphaComponent == 1
            // At 1× the cutout edges are antialiased.
            hasCutout = hasCutout || pixel.alphaComponent < 0.05
          }
        }
      }
      #expect(hasCutout && hasOpaqueCenter)
      #expect(image.colorAt(x: 2 * scale, y: 9 * scale)?.alphaComponent == 1)
    }
  }
}
