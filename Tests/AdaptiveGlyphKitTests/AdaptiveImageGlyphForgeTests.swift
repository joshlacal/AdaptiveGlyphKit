import CoreGraphics
import ImageIO
import Testing

@testable import AdaptiveGlyphKit

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

#if !os(watchOS)
  @Suite("AdaptiveImageGlyphForge")
  struct AdaptiveImageGlyphForgeTests {

    @Test("forges an accepted glyph and round-trips the identifier", .requiresHEICEncoder)
    func forgesAcceptedGlyphWithIdentifier() throws {
      let id = "6C7E1A2B-0000-4AAA-8BBB-1234567890AB"
      let glyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: TestImageSupport.blueCirclePNG(), contentIdentifier: id),
        "expected the forged glyph to be accepted by NSAdaptiveImageGlyph")
      #expect(glyph.contentIdentifier == id)
    }

    @Test("round-trips the accessibility description into contentDescription", .requiresHEICEncoder)
    func roundTripsDescription() throws {
      let glyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: TestImageSupport.blueCirclePNG(),
          contentIdentifier: "6C7E1A2B-0000-4AAA-8BBB-1234567890AC",
          accessibilityDescription: "a round blue emoji"))
      #expect(glyph.contentDescription == "a round blue emoji")
    }

    @Test("returns nil for non-image data rather than trapping")
    func returnsNilForGarbage() {
      let glyph = AdaptiveImageGlyphForge.makeGlyph(
        imageData: Data([0x00, 0x01, 0x02, 0x03]),
        contentIdentifier: "x")
      #expect(glyph == nil)
    }

    @Test("makeImageContent throws cannotDecodeImage for non-image data")
    func throwsForGarbage() {
      #expect(throws: GlyphForgeError.cannotDecodeImage) {
        try AdaptiveImageGlyphForge.makeImageContent(
          imageData: Data([0x00, 0x01, 0x02, 0x03]), contentIdentifier: "x")
      }
    }

    @Test("forges from a CGImage directly", .requiresHEICEncoder)
    func forgesFromCGImage() throws {
      let source = try #require(
        CGImageSourceCreateWithData(TestImageSupport.blueCirclePNG() as CFData, nil))
      let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      let id = "11112222-0000-4333-8444-555566667777"
      let glyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          cgImage: cg,
          contentIdentifier: id,
          maximumDimension: 64))
      #expect(glyph.contentIdentifier == id)
    }

    @Test("cached image content round-trips through makeGlyph(imageContent:)", .requiresHEICEncoder)
    func imageContentRoundTrips() throws {
      let id = "AAAA1111-0000-4BBB-8CCC-DDDDEEEEFFFF"
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: TestImageSupport.blueCirclePNG(),
        contentIdentifier: id,
        accessibilityDescription: "desc")
      let expectedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: id,
        accessibilityDescription: "desc")
      let glyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: content))
      #expect(glyph.contentIdentifier == expectedID)
      #expect(glyph.contentDescription == "desc")
    }

    @Test("downsamples oversized images to the pixel cap", .requiresHEICEncoder)
    func downsamplesLargeImages() throws {
      let big = TestImageSupport.blueCirclePNG(size: 2048)
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: big, contentIdentifier: "cap-test", maximumDimension: 256)
      let source = try #require(CGImageSourceCreateWithData(content as CFData, nil))
      let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(
        decoded.width <= 256 && decoded.height <= 256,
        "expected downsample to <=256, got \(decoded.width)x\(decoded.height)")
    }

    @Test("rejects non-forged image content (exercises the nil path)")
    func rejectsNonForgedContent() {
      // Garbage bytes and a plain PNG are rejected by the bounded preflight
      // before NSAdaptiveImageGlyph is consulted. The system-rejection branch
      // itself is covered by ImageContentConsumptionTests with the
      // no-document-name.heic fixture, which passes preflight.
      #expect(
        AdaptiveImageGlyphForge.makeGlyph(imageContent: Data([0x00, 0x01, 0x02, 0x03])) == nil)
      #expect(
        AdaptiveImageGlyphForge.makeGlyph(imageContent: TestImageSupport.blueCirclePNG()) == nil)
    }

    @Test("non-finite / overflowing maximumDimension does not trap", .requiresHEICEncoder)
    func nonFiniteMaximumDimension() throws {
      for dim in [CGFloat.infinity, .greatestFiniteMagnitude, .nan] {
        let data = try AdaptiveImageGlyphForge.makeImageContent(
          imageData: TestImageSupport.blueCirclePNG(),
          contentIdentifier: "dim-test",
          maximumDimension: dim)
        #expect(!data.isEmpty)
      }
    }

    @Test("resizedImage preserves Display P3 color space and falls back to sRGB for non-RGB inputs")
    func resizedImageColorSpacePolicy() throws {
      let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
      let p3Context = try #require(
        CGContext(
          data: nil,
          width: 128,
          height: 128,
          bitsPerComponent: 8,
          bytesPerRow: 128 * 4,
          space: displayP3,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      let p3Red = try #require(CGColor(colorSpace: displayP3, components: [1, 0, 0, 1]))
      p3Context.setFillColor(p3Red)
      p3Context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
      let p3Image = try #require(p3Context.makeImage())

      let resizedP3 = try #require(
        AdaptiveImageGlyphForge.resizedImage(p3Image, maximumPixelDimension: 64))
      #expect(resizedP3.width == 64)
      #expect(resizedP3.height == 64)
      #expect(resizedP3.colorSpace?.name as String? == CGColorSpace.displayP3 as String)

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
    }

    @Test("rejects empty and whitespace-only content identifiers")
    func rejectsBlankContentIdentifiers() {
      let png = TestImageSupport.blueCirclePNG()
      let cgImage = EncodingTestFixtures.solidImage(width: 64, height: 64)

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

      #expect(throws: GlyphForgeError.invalidContentIdentifier) {
        try AdaptiveImageGlyphForge.makeImageContent(
          imageData: Data([0x00, 0x01, 0x02, 0x03]), contentIdentifier: "   ")
      }
    }

    @Test(
      "trims metadata and omits TIFF ImageDescription when accessibilityDescription is blank",
      .requiresHEICEncoder)
    func trimsMetadataAndOmitsBlankAccessibilityDescription() throws {
      for blank in ["", "   ", "\t\n "] {
        let content = try AdaptiveImageGlyphForge.makeImageContent(
          imageData: TestImageSupport.blueCirclePNG(),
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
        imageData: TestImageSupport.blueCirclePNG(),
        contentIdentifier: "  trimmed-id-2  ",
        accessibilityDescription: "  trimmed description  ")
      let expectedScopedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: "trimmed-id-2",
        accessibilityDescription: "trimmed description")
      let source = try #require(
        CGImageSourceCreateWithData(contentWithDescription as CFData, nil))
      let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
      #expect(tiff[kCGImagePropertyTIFFDocumentName] as? String == expectedScopedID)
      #expect(tiff[kCGImagePropertyTIFFImageDescription] as? String == "trimmed description")
    }

    @Test(
      "isolates distinct descriptions for the same base identifier in one process without embedding raw alt text",
      .requiresHEICEncoder)
    func isolatesDistinctDescriptionsForSameBaseIdentifier() throws {
      let png = TestImageSupport.blueCirclePNG()
      let baseID = "shared-base-id-isolation"
      let firstDescription = "secret user alt text alpha"
      let secondDescription = "secret user alt text beta"

      let firstGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: png,
          contentIdentifier: baseID,
          accessibilityDescription: firstDescription))
      let secondGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: png,
          contentIdentifier: baseID,
          accessibilityDescription: secondDescription))
      let unlabeledGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: png,
          contentIdentifier: baseID,
          accessibilityDescription: nil))

      #expect(firstGlyph.contentDescription == firstDescription)
      #expect(secondGlyph.contentDescription == secondDescription)
      #expect(unlabeledGlyph.contentDescription.isEmpty)
      #expect(firstGlyph.contentIdentifier != secondGlyph.contentIdentifier)
      #expect(firstGlyph.contentIdentifier != unlabeledGlyph.contentIdentifier)
      #expect(secondGlyph.contentIdentifier != unlabeledGlyph.contentIdentifier)
      #expect(firstGlyph.contentIdentifier.hasPrefix(baseID))
      #expect(!firstGlyph.contentIdentifier.contains(firstDescription))
      #expect(!secondGlyph.contentIdentifier.contains(secondDescription))
    }

    @Test(
      "exact identifierPolicy writes unmodified contentIdentifier into TIFF DocumentName",
      .requiresHEICEncoder)
    func exactIdentifierPolicyWritesVerbatimDocumentName() throws {
      let exactID = "exact-policy-id"
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: TestImageSupport.blueCirclePNG(),
        contentIdentifier: "  \(exactID)  ",
        accessibilityDescription: "exact description",
        identifierPolicy: .exact)
      let source = try #require(CGImageSourceCreateWithData(content as CFData, nil))
      let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
      #expect(tiff[kCGImagePropertyTIFFDocumentName] as? String == exactID)
      #expect(tiff[kCGImagePropertyTIFFImageDescription] as? String == "exact description")
    }
  }
#endif
