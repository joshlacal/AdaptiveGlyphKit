import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import AdaptiveGlyphKit

#if !os(watchOS)
  @Suite("Forge dimension policy")
  struct ForgeDimensionPolicyTests {
    private static func twoToneImage(width: Int, height: Int) throws -> CGImage {
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      let context = try #require(
        CGContext(
          data: nil,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: width * 4,
          space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      let halfWidth = width / 2
      context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: halfWidth, height: height))
      context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
      context.fill(CGRect(x: halfWidth, y: 0, width: width - halfWidth, height: height))
      return try #require(context.makeImage())
    }

    private static func orientedJPEGData(
      from image: CGImage,
      orientation: CGImagePropertyOrientation
    ) throws -> Data {
      let output = NSMutableData()
      let destination = try #require(
        CGImageDestinationCreateWithData(
          output, UTType.jpeg.identifier as CFString, 1, nil))
      let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation.rawValue
      ]
      CGImageDestinationAddImage(destination, image, properties as CFDictionary)
      try #require(CGImageDestinationFinalize(destination))
      return output as Data
    }

    private static func decodeImageAndOrientation(
      from data: Data
    ) throws -> (image: CGImage, orientation: UInt32?) {
      let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
      let source = try #require(CGImageSourceCreateWithData(data as CFData, sourceOptions))
      let properties =
        CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any]
      let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      return (image, orientation)
    }

    private static func pixelRGB(
      in image: CGImage,
      x: Int,
      y: Int
    ) throws -> (red: UInt8, green: UInt8, blue: UInt8) {
      let width = image.width
      let height = image.height
      let bytesPerRow = width * 4
      var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
      let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      try buffer.withUnsafeMutableBytes { rawBuffer in
        let context = try #require(
          CGContext(
            data: rawBuffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      }
      let offset = (y * width + x) * 4
      return (buffer[offset], buffer[offset + 1], buffer[offset + 2])
    }

    @Test(
      "normalizes hostile dimensions without trapping",
      arguments: [
        (CGFloat.nan, 1_024),
        (CGFloat.infinity, 1_024),
        (-CGFloat.infinity, 1_024),
        (CGFloat.greatestFiniteMagnitude, 1_024),
        (CGFloat.zero, 512),
        (CGFloat(-50), 512),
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
      "image-data downsampling honors maximumDimension and bakes in EXIF orientation",
      .requiresHEICEncoder)
    func downsamplesAndPreservesEXIFOrientation() throws {
      let source = try Self.twoToneImage(width: 2_048, height: 1_024)
      let cases:
        [(
          orientation: CGImagePropertyOrientation,
          expectedWidth: Int,
          expectedHeight: Int,
          redSample: (x: Int, y: Int),
          blueSample: (x: Int, y: Int)
        )] = [
          (.up, 256, 128, (64, 64), (192, 64)),
          (.down, 256, 128, (192, 64), (64, 64)),
          (.right, 128, 256, (64, 64), (64, 192)),
          (.left, 128, 256, (64, 192), (64, 64)),
        ]

      for testCase in cases {
        let orientedJPEG = try Self.orientedJPEGData(
          from: source, orientation: testCase.orientation)
        let content = try AdaptiveImageGlyphForge.makeImageContent(
          imageData: orientedJPEG,
          contentIdentifier: "exif-downsample-\(testCase.orientation.rawValue)",
          maximumDimension: 256)
        let (decoded, decodedOrientation) = try Self.decodeImageAndOrientation(from: content)
        #expect(decoded.width == testCase.expectedWidth)
        #expect(decoded.height == testCase.expectedHeight)
        #expect(
          decodedOrientation == nil
            || decodedOrientation == CGImagePropertyOrientation.up.rawValue)

        let redPixel = try Self.pixelRGB(
          in: decoded, x: testCase.redSample.x, y: testCase.redSample.y)
        #expect(redPixel.red > 180 && redPixel.blue < 75)

        let bluePixel = try Self.pixelRGB(
          in: decoded, x: testCase.blueSample.x, y: testCase.blueSample.y)
        #expect(bluePixel.blue > 180 && bluePixel.red < 75)
      }
    }

    @Test(
      "image-data path applies EXIF orientation without upscaling small inputs",
      .requiresHEICEncoder)
    func preservesEXIFOrientationWithoutUpscalingSmallImageData() throws {
      let source = try Self.twoToneImage(width: 64, height: 32)
      let orientedJPEG = try Self.orientedJPEGData(from: source, orientation: .right)
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: orientedJPEG,
        contentIdentifier: "exif-no-upscale",
        maximumDimension: 256)
      let (decoded, decodedOrientation) = try Self.decodeImageAndOrientation(from: content)
      #expect(decoded.width == 32)
      #expect(decoded.height == 64)
      #expect(
        decodedOrientation == nil
          || decodedOrientation == CGImagePropertyOrientation.up.rawValue)

      let topPixel = try Self.pixelRGB(in: decoded, x: 16, y: 16)
      #expect(topPixel.red > 180 && topPixel.blue < 75)

      let bottomPixel = try Self.pixelRGB(in: decoded, x: 16, y: 48)
      #expect(bottomPixel.blue > 180 && bottomPixel.red < 75)
    }
  }
#endif
