import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import AdaptiveGlyphKit

#if !os(watchOS)
  @Suite("Forge optimizations")
  struct ForgeOptimizationTests {

    @Test("resizedImage selects native 32-bit opaque layout for opaque inputs")
    func resizedImagePreservesOpaqueLayout() throws {
      let source = EncodingTestFixtures.opaqueSolidImage(width: 300, height: 200)
      let resized = try #require(
        AdaptiveImageGlyphForge.resizedImage(source, maximumPixelDimension: 128))
      #expect(resized.width == 128)
      #expect(resized.alphaInfo == .noneSkipFirst)
      #expect(
        (resized.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
          == CGBitmapInfo.byteOrder32Little.rawValue)
      #expect(resized.bytesPerRow >= resized.width * 4)
    }

    @Test("resizedImage selects native 32BGRA premultiplied alpha for translucent inputs")
    func resizedImageUsesNativeBGRAForTranslucentInputs() throws {
      let source = EncodingTestFixtures.translucentImage(width: 300, height: 200)
      let resized = try #require(
        AdaptiveImageGlyphForge.resizedImage(source, maximumPixelDimension: 128))
      #expect(resized.width == 128)
      #expect(resized.alphaInfo == .premultipliedFirst)
      #expect(
        (resized.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
          == CGBitmapInfo.byteOrder32Little.rawValue)
      #expect(resized.bytesPerRow >= resized.width * 4)

      let cornerAlpha = try Self.sampleAlpha(of: resized, x: 0, y: 0)
      let centerAlpha = try Self.sampleAlpha(
        of: resized, x: resized.width / 2, y: resized.height / 2)
      #expect(cornerAlpha == 0)
      #expect(centerAlpha > 60 && centerAlpha < 200)
    }

    @Test("resizedImage preserves Display P3 color space and falls back to sRGB for non-RGB inputs")
    func resizedImageColorSpaceAndLayoutPolicy() throws {
      let p3Translucent = EncodingTestFixtures.displayP3Image(
        width: 256, height: 256, opaque: false)
      let resizedP3Translucent = try #require(
        AdaptiveImageGlyphForge.resizedImage(p3Translucent, maximumPixelDimension: 64))
      #expect(resizedP3Translucent.width == 64)
      #expect(resizedP3Translucent.height == 64)
      #expect(resizedP3Translucent.colorSpace?.name as String? == CGColorSpace.displayP3 as String)
      #expect(resizedP3Translucent.alphaInfo == .premultipliedFirst)
      #expect(
        (resizedP3Translucent.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
          == CGBitmapInfo.byteOrder32Little.rawValue)

      let p3Opaque = EncodingTestFixtures.displayP3Image(width: 256, height: 256, opaque: true)
      let resizedP3Opaque = try #require(
        AdaptiveImageGlyphForge.resizedImage(p3Opaque, maximumPixelDimension: 64))
      #expect(resizedP3Opaque.width == 64)
      #expect(resizedP3Opaque.height == 64)
      #expect(resizedP3Opaque.colorSpace?.name as String? == CGColorSpace.displayP3 as String)
      #expect(resizedP3Opaque.alphaInfo == .noneSkipFirst)
      #expect(
        (resizedP3Opaque.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
          == CGBitmapInfo.byteOrder32Little.rawValue)

      let gray = CGColorSpaceCreateDeviceGray()
      let grayContext = try #require(
        CGContext(
          data: nil,
          width: 128,
          height: 128,
          bitsPerComponent: 8,
          bytesPerRow: 128,
          space: gray,
          bitmapInfo: CGImageAlphaInfo.none.rawValue))
      grayContext.setFillColor(gray: 0.5, alpha: 1)
      grayContext.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
      let grayImage = try #require(grayContext.makeImage())

      let resizedGray = try #require(
        AdaptiveImageGlyphForge.resizedImage(grayImage, maximumPixelDimension: 64))
      #expect(resizedGray.width == 64)
      #expect(resizedGray.height == 64)
      #expect(resizedGray.colorSpace?.name as String? == CGColorSpace.sRGB as String)
      #expect(resizedGray.alphaInfo == .noneSkipFirst)
      #expect(
        (resizedGray.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
          == CGBitmapInfo.byteOrder32Little.rawValue)
    }

    @Test("opaque CGImage inputs encode to HEIC without an alpha channel", .requiresHEICEncoder)
    func opaqueCGImageEncodesWithoutAlpha() throws {
      let source = EncodingTestFixtures.opaqueSolidImage(width: 256, height: 256)
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: source,
        contentIdentifier: "opaque-heic-test",
        maximumDimension: 128)
      let imageSource = try #require(CGImageSourceCreateWithData(content as CFData, nil))
      let decoded = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
      let isOpaque = [.none, .noneSkipLast, .noneSkipFirst].contains(decoded.alphaInfo)
      #expect(
        isOpaque,
        "expected opaque HEIC without alpha channel, got alphaInfo=\(decoded.alphaInfo.rawValue)")
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: content) != nil)
    }

    @Test(
      "translucent CGImage inputs preserve transparency after resize and HEIC encoding",
      .requiresHEICEncoder)
    func translucentCGImagePreservesAlphaAfterResize() throws {
      let source = EncodingTestFixtures.translucentImage(width: 256, height: 256)
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: source,
        contentIdentifier: "translucent-heic-test",
        maximumDimension: 128)
      let imageSource = try #require(CGImageSourceCreateWithData(content as CFData, nil))
      let decoded = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
      let hasAlpha = ![.none, .noneSkipLast, .noneSkipFirst].contains(decoded.alphaInfo)
      #expect(
        hasAlpha,
        "expected translucent HEIC with alpha channel, got alphaInfo=\(decoded.alphaInfo.rawValue)")
      let cornerAlpha = try Self.sampleAlpha(of: decoded, x: 0, y: 0)
      let centerAlpha = try Self.sampleAlpha(
        of: decoded, x: decoded.width / 2, y: decoded.height / 2)
      #expect(cornerAlpha < 40)
      #expect(centerAlpha > 60 && centerAlpha < 200)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: content) != nil)
    }

    @Test("rejects empty and whitespace-only content identifiers")
    func rejectsBlankContentIdentifiers() throws {
      let cgImage = EncodingTestFixtures.solidImage(width: 64, height: 64)
      let png = try EncodingTestFixtures.pngData(from: cgImage)

      for blank in ["", " ", "\t\n  "] {
        #expect(throws: GlyphForgeError.invalidContentIdentifier) {
          try AdaptiveImageGlyphForge.makeImageContent(
            imageData: png, contentIdentifier: blank)
        }
        #expect(throws: GlyphForgeError.invalidContentIdentifier) {
          try AdaptiveImageGlyphForge.makeImageContent(
            cgImage: cgImage, contentIdentifier: blank)
        }
        #expect(
          AdaptiveImageGlyphForge.makeGlyph(
            imageData: png, contentIdentifier: blank) == nil)
        #expect(
          AdaptiveImageGlyphForge.makeGlyph(
            cgImage: cgImage, contentIdentifier: blank) == nil)
      }
    }

    @Test(
      "trims metadata and omits TIFF ImageDescription when accessibilityDescription is blank",
      .requiresHEICEncoder)
    func trimsMetadataAndOmitsBlankAccessibilityDescription() throws {
      let cgImage = EncodingTestFixtures.opaqueSolidImage(width: 128, height: 128)
      let png = try EncodingTestFixtures.pngData(from: cgImage)

      for blank in ["", "   ", "\t\n "] {
        let content = try AdaptiveImageGlyphForge.makeImageContent(
          imageData: png,
          contentIdentifier: "  trimmed-id  ",
          accessibilityDescription: blank)
        let source = try #require(CGImageSourceCreateWithData(content as CFData, nil))
        let properties = try #require(
          CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(tiff[kCGImagePropertyTIFFDocumentName] as? String == "trimmed-id")
        #expect(tiff[kCGImagePropertyTIFFImageDescription] == nil)
      }

      let contentWithDescription = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: cgImage,
        contentIdentifier: "  trimmed-id-2  ",
        accessibilityDescription: "  trimmed description  ",
        compressionQuality: 0.7)
      let expectedScopedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: "trimmed-id-2",
        accessibilityDescription: "trimmed description")
      let source = try #require(CGImageSourceCreateWithData(contentWithDescription as CFData, nil))
      let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
      #expect(tiff[kCGImagePropertyTIFFDocumentName] as? String == expectedScopedID)
      #expect(tiff[kCGImagePropertyTIFFImageDescription] as? String == "trimmed description")
    }

    @Test(
      "normalizes compression quality within 0.0...1.0",
      arguments: [
        (CGFloat.nan, AdaptiveImageGlyphForge.defaultCompressionQuality),
        (-CGFloat.infinity, CGFloat(0)),
        (CGFloat(-0.5), CGFloat(0)),
        (CGFloat(0), CGFloat(0)),
        (CGFloat(0.5), CGFloat(0.5)),
        (CGFloat(1), CGFloat(1)),
        (CGFloat(1.5), CGFloat(1)),
        (CGFloat.infinity, CGFloat(1)),
      ])
    func normalizesCompressionQuality(input: CGFloat, expected: CGFloat) {
      #expect(AdaptiveImageGlyphForge.normalizedCompressionQuality(input) == expected)
    }

    @Test(
      "default and explicit compression quality control HEIC payload size for CGImage and imageData",
      .requiresHEICEncoder)
    func customQualityReducesPayloadSize() throws {
      let noise = EncodingTestFixtures.deterministicNoiseImage(size: 256, seed: 0xC0FFEE)
      let maxQuality = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: noise,
        contentIdentifier: "quality-max",
        compressionQuality: 1.0)
      let defaultQuality = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: noise,
        contentIdentifier: "quality-default")
      let lowQuality = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: noise,
        contentIdentifier: "quality-low",
        compressionQuality: 0.3)

      #expect(defaultQuality.count < maxQuality.count)
      #expect(lowQuality.count < defaultQuality.count)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: maxQuality) != nil)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: defaultQuality) != nil)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: lowQuality) != nil)

      let noisePNG = try EncodingTestFixtures.pngData(from: noise)
      let dataMaxQuality = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: "data-quality-max",
        compressionQuality: 1.0)
      let dataDefaultQuality = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: "data-quality-default")
      let dataLowQuality = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: "data-quality-low",
        compressionQuality: 0.3)

      #expect(dataDefaultQuality.count < dataMaxQuality.count)
      #expect(dataLowQuality.count < dataDefaultQuality.count)
      #expect(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: noisePNG,
          contentIdentifier: "glyph-quality-default") != nil)
      #expect(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: noisePNG,
          contentIdentifier: "glyph-quality-explicit",
          compressionQuality: 0.5) != nil)
    }

    @Test("estimatedOutputCapacity stays bounded across dimensions")
    func estimatedOutputCapacityBounds() {
      let minCapacity = 16_384
      let maxCapacity = AdaptiveImageGlyphForge.maximumImageContentByteCount / 2
      #expect(AdaptiveImageGlyphForge.estimatedOutputCapacity(width: 0, height: 0) == minCapacity)
      #expect(
        AdaptiveImageGlyphForge.estimatedOutputCapacity(width: -10, height: 64) == minCapacity)
      #expect(AdaptiveImageGlyphForge.estimatedOutputCapacity(width: 64, height: 64) == minCapacity)
      #expect(
        AdaptiveImageGlyphForge.estimatedOutputCapacity(width: 512, height: 512) == 131_072)
      #expect(
        AdaptiveImageGlyphForge.estimatedOutputCapacity(width: 1_024, height: 1_024) == maxCapacity)
      #expect(
        AdaptiveImageGlyphForge.estimatedOutputCapacity(width: Int.max, height: 2) == maxCapacity)
    }

    @Test("transferFinalizedData transfers NSMutableData without copying")
    func transferFinalizedDataZeroCopy() throws {
      let empty = try #require(NSMutableData(capacity: 16))
      #expect(AdaptiveImageGlyphForge.transferFinalizedData(empty).isEmpty)

      let bytes: [UInt8] = Array(0..<64)
      let buffer = try #require(NSMutableData(capacity: bytes.count))
      buffer.append(bytes, length: bytes.count)
      let expectedAddress = buffer.bytes
      let transferred = AdaptiveImageGlyphForge.transferFinalizedData(buffer)
      #expect(transferred == Data(bytes))
      let actualAddress = transferred.withUnsafeBytes { $0.baseAddress }
      #expect(actualAddress == expectedAddress)
    }

    private static func sampleAlpha(of image: CGImage, x: Int, y: Int) throws -> UInt8 {
      var pixel: [UInt8] = [0, 0, 0, 0]
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      try pixel.withUnsafeMutableBytes { buffer in
        let context = try #require(
          CGContext(
            data: buffer.baseAddress,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(
          image,
          in: CGRect(
            x: -CGFloat(x),
            y: -CGFloat(y),
            width: CGFloat(image.width),
            height: CGFloat(image.height)))
      }
      return pixel[3]
    }
  }
#endif
