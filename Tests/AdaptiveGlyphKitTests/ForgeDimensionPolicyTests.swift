import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AdaptiveGlyphKit

#if !os(watchOS)
@Suite("Forge dimension policy")
struct ForgeDimensionPolicyTests {
  private static func orientedJPEGData(
    from image: CGImage,
    orientation: CGImagePropertyOrientation
  ) throws -> Data {
    let output = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(
        output, UTType.jpeg.identifier as CFString, 1, nil))
    let properties: [CFString: Any] = [
      kCGImagePropertyOrientation: orientation.rawValue,
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
  }

  @Test(
    "normalizes hostile dimensions without trapping",
    arguments: [
      (CGFloat.nan, 1_024),
      (CGFloat.infinity, 1_024),
      (-CGFloat.infinity, 1_024),
      (CGFloat.greatestFiniteMagnitude, 1_024),
      (CGFloat.zero, 1),
      (CGFloat(-50), 1),
      (CGFloat(0.75), 1),
      (CGFloat(1.75), 1),
      (CGFloat(512.75), 512),
      (CGFloat(1_025), 1_024),
      (CGFloat(512), 512),
    ])
  func normalizes(input: CGFloat, expected: Int) {
    #expect(AdaptiveImageGlyphForge.normalizedPixelDimension(input) == expected)
  }

  @Test("both Data and CGImage inputs honor the same 1,024-pixel ceiling", .requiresHEICEncoder)
  func boundsBothPaths() throws {
    let source = EncodingTestFixtures.solidImage(width: 2_048, height: 1_536)
    let png = try EncodingTestFixtures.pngData(from: source)
    let fromData = try AdaptiveImageGlyphForge.makeImageContent(
      imageData: png,
      contentIdentifier: "data-cap",
      maximumDimension: .greatestFiniteMagnitude)
    let fromCG = try AdaptiveImageGlyphForge.makeImageContent(
      cgImage: source,
      contentIdentifier: "cg-cap",
      maximumDimension: .greatestFiniteMagnitude)
    let dataMaximumEdge = try EncodingTestFixtures.maximumEdge(of: fromData)
    let cgMaximumEdge = try EncodingTestFixtures.maximumEdge(of: fromCG)
    #expect(dataMaximumEdge == 1_024)
    #expect(cgMaximumEdge == 1_024)
  }

  @Test("CGImage resizing floors scaled edges, keeps them positive, and never upscales")
  func resizePolicy() throws {
    let thin = EncodingTestFixtures.solidImage(width: 2_048, height: 3)
    let resized = try #require(
      AdaptiveImageGlyphForge.resizedImage(thin, maximumPixelDimension: 1_024))
    #expect(resized.width == 1_024)
    #expect(resized.height == 1)

    let small = EncodingTestFixtures.solidImage(width: 17, height: 9)
    let notUpscaled = try #require(
      AdaptiveImageGlyphForge.resizedImage(small, maximumPixelDimension: 1_024))
    #expect(notUpscaled.width == 17)
    #expect(notUpscaled.height == 9)
  }

  @Test(
    "image-data downsampling honors maximumDimension and preserves EXIF orientation",
    .requiresHEICEncoder)
  func downsamplesAndPreservesEXIFOrientation() throws {
    let source = EncodingTestFixtures.solidImage(width: 2_048, height: 1_024)
    let orientedJPEG = try Self.orientedJPEGData(from: source, orientation: .right)
    let content = try AdaptiveImageGlyphForge.makeImageContent(
      imageData: orientedJPEG,
      contentIdentifier: "exif-downsample",
      maximumDimension: 256)
    let decodedSource = try #require(
      CGImageSourceCreateWithData(
        content as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(decodedSource, 0, nil))
    #expect(decoded.width == 128)
    #expect(decoded.height == 256)
  }

  @Test("empty and corrupt image containers throw cannotDecodeImage")
  func rejectsEmptyAndCorruptContainers() {
    let truncatedPNGHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    for input in [Data(), Data([0x00, 0x01, 0x02, 0x03]), truncatedPNGHeader] {
      #expect(throws: GlyphForgeError.cannotDecodeImage) {
        try AdaptiveImageGlyphForge.makeImageContent(
          imageData: input,
          contentIdentifier: "invalid-container")
      }
    }
  }

  @Test("header preflight rejects non-positive or malformed dimensions while allowing omitted keys")
  func preflightReportedDimensions() {
    #expect(AdaptiveImageGlyphForge.hasValidReportedDimensions(in: [:]))
    #expect(
      AdaptiveImageGlyphForge.hasValidReportedDimensions(
        in: [kCGImagePropertyPixelWidth: NSNumber(value: 4_096)]))
    #expect(
      AdaptiveImageGlyphForge.hasValidReportedDimensions(
        in: [
          kCGImagePropertyPixelWidth: NSNumber(value: 4_096),
          kCGImagePropertyPixelHeight: NSNumber(value: 3_072),
        ]))

    for invalid: Any in [
      NSNumber(value: 0),
      NSNumber(value: -1),
      NSNumber(value: Double.nan),
      NSNumber(value: Double.infinity),
      NSNumber(value: -Double.infinity),
      NSNumber(value: true),
      NSNumber(value: false),
      "128",
    ] {
      #expect(
        AdaptiveImageGlyphForge.hasValidReportedDimensions(
          in: [
            kCGImagePropertyPixelWidth: invalid,
            kCGImagePropertyPixelHeight: NSNumber(value: 128),
          ]) == false)
      #expect(
        AdaptiveImageGlyphForge.hasValidReportedDimensions(
          in: [
            kCGImagePropertyPixelWidth: NSNumber(value: 128),
            kCGImagePropertyPixelHeight: invalid,
          ]) == false)
    }
  }
}
#endif
