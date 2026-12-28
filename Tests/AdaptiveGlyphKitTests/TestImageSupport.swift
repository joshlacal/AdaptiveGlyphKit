import CoreGraphics

#if !os(watchOS)
  import Foundation
  import ImageIO
  import Testing
  import UniformTypeIdentifiers
  @testable import AdaptiveGlyphKit

  #if canImport(UIKit)
    import UIKit
  #elseif canImport(AppKit)
    import AppKit
  #endif
#endif

/// Shared CoreGraphics rasterization, pixel inspection, and artwork helpers for tests.
enum TestImageSupport {
  private static var sRGBColorSpace: CGColorSpace {
    CGColorSpace(name: CGColorSpace.sRGB)!
  }

  /// Rasterize `image` into an sRGB RGBA8 premultiplied-last pixel buffer.
  static func rgba8Pixels(of image: CGImage) -> [UInt8] {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else { return [] }
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    let context = CGContext(
      data: &pixels,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: bytesPerRow,
      space: sRGBColorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return pixels
  }

  /// Count chromatic (colored, non-transparent) pixels in `image`.
  static func chromaticPixelCount(in image: CGImage) -> Int {
    let pixels = rgba8Pixels(of: image)
    var colored = 0
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      let r = pixels[offset]
      let g = pixels[offset + 1]
      let b = pixels[offset + 2]
      let a = pixels[offset + 3]
      if a > 40, Int(max(r, max(g, b))) - Int(min(r, min(g, b))) > 24 {
        colored += 1
      }
    }
    return colored
  }

  /// Count blue-dominant and non-transparent pixels in `image`.
  static func blueAndAlphaCoverage(in image: CGImage) -> (blue: Int, alpha: Int) {
    let pixels = rgba8Pixels(of: image)
    var blue = 0
    var alpha = 0
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      let red = Int(pixels[offset])
      let green = Int(pixels[offset + 1])
      let blueChannel = Int(pixels[offset + 2])
      let alphaChannel = Int(pixels[offset + 3])
      if alphaChannel > 40 { alpha += 1 }
      if alphaChannel > 40, blueChannel > red + 40, blueChannel > green + 20 {
        blue += 1
      }
    }
    return (blue, alpha)
  }

  /// Sample the alpha byte of the top-left pixel of `image`.
  static func topLeftCornerAlpha(of image: CGImage) -> UInt8 {
    var pixel: [UInt8] = [0, 0, 0, 0]
    let context = CGContext(
      data: &pixel,
      width: 1,
      height: 1,
      bitsPerComponent: 8,
      bytesPerRow: 4,
      space: sRGBColorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Draw the image so its top-left corner lands on our 1×1 context.
    context.draw(
      image,
      in: CGRect(
        x: 0,
        y: 1 - CGFloat(image.height),
        width: CGFloat(image.width),
        height: CGFloat(image.height)))
    return pixel[3]
  }

  #if !os(watchOS)
    /// Render a solid blue circle on a transparent sRGB background.
    static func blueCircleImage(width: Int, height: Int) -> CGImage {
      let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: sRGBColorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      let bounds = CGRect(x: 0, y: 0, width: width, height: height)
      context.clear(bounds)
      context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 1))
      context.fillEllipse(in: bounds.insetBy(dx: bounds.width / 16, dy: bounds.height / 16))
      return context.makeImage()!
    }

    /// Encode a `size`×`size` blue-circle PNG with CoreGraphics so tests are platform-independent.
    static func blueCirclePNG(size: Int = 128) -> Data {
      let image = blueCircleImage(width: size, height: size)
      let output = NSMutableData()
      let destination = CGImageDestinationCreateWithData(
        output, UTType.png.identifier as CFString, 1, nil)!
      CGImageDestinationAddImage(destination, image, nil)
      CGImageDestinationFinalize(destination)
      return output as Data
    }

    /// Forge a sample `NSAdaptiveImageGlyph` from the shared blue-circle PNG artwork.
    static func sampleGlyph(
      contentIdentifier: String,
      accessibilityDescription: String = "sample"
    ) throws -> NSAdaptiveImageGlyph {
      try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: blueCirclePNG(),
          contentIdentifier: contentIdentifier,
          accessibilityDescription: accessibilityDescription))
    }
  #endif
}
