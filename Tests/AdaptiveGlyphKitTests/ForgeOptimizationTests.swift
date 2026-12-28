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

  @Test("resizedImage selects native 32BGRA premultiplied alpha for transparent inputs")
  func resizedImageUsesNativeBGRAForTransparentInputs() throws {
    let source = EncodingTestFixtures.solidImage(width: 300, height: 200)
    let resized = try #require(
      AdaptiveImageGlyphForge.resizedImage(source, maximumPixelDimension: 128))
    #expect(resized.width == 128)
    #expect(resized.alphaInfo == .premultipliedFirst)
    #expect(
      (resized.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
        == CGBitmapInfo.byteOrder32Little.rawValue)
    #expect(resized.bytesPerRow >= resized.width * 4)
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
    "lower compression quality produces smaller HEIC payloads than maximum quality",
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
    #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: lowQuality) != nil)
  }

  @Test("estimatedOutputCapacity stays bounded across dimensions")
  func estimatedOutputCapacityBounds() {
    let minCapacity = 16_384
    let maxCapacity = AdaptiveImageGlyphForge.maximumImageContentByteCount / 2
    #expect(AdaptiveImageGlyphForge.estimatedOutputCapacity(width: 0, height: 0) == minCapacity)
    #expect(AdaptiveImageGlyphForge.estimatedOutputCapacity(width: -10, height: 64) == minCapacity)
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

    let bytes: [UInt8] = Array(0 ..< 64)
    let buffer = try #require(NSMutableData(capacity: bytes.count))
    buffer.append(bytes, length: bytes.count)
    let expectedAddress = buffer.bytes
    let transferred = AdaptiveImageGlyphForge.transferFinalizedData(buffer)
    #expect(transferred == Data(bytes))
    let actualAddress = transferred.withUnsafeBytes { $0.baseAddress }
    #expect(actualAddress == expectedAddress)
  }
}
#endif
