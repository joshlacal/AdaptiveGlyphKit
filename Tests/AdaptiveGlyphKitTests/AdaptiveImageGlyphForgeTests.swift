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
      AdaptiveImageGlyphForge.makeGlyph(imageData: TestImageSupport.blueCirclePNG(), contentIdentifier: id),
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
    let source = try #require(CGImageSourceCreateWithData(TestImageSupport.blueCirclePNG() as CFData, nil))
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
      imageData: TestImageSupport.blueCirclePNG(), contentIdentifier: id, accessibilityDescription: "desc")
    let glyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: content))
    #expect(glyph.contentIdentifier == id)
    #expect(glyph.contentDescription == "desc")
  }

  @Test("downsamples oversized images to the pixel cap", .requiresHEICEncoder)
  func downsamplesLargeImages() throws {
    let big = TestImageSupport.blueCirclePNG(size: 2048)
    let content = try AdaptiveImageGlyphForge.makeImageContent(
      imageData: big, contentIdentifier: "cap-test", maximumDimension: 256)
    let source = try #require(CGImageSourceCreateWithData(content as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width <= 256 && decoded.height <= 256,
      "expected downsample to <=256, got \(decoded.width)x\(decoded.height)")
  }

  @Test("rejects non-forged image content (exercises the nil path)")
  func rejectsNonForgedContent() {
    // Garbage bytes and a plain PNG are rejected by the bounded preflight
    // before NSAdaptiveImageGlyph is consulted. The system-rejection branch
    // itself is covered by ImageContentConsumptionTests with the
    // no-document-name.heic fixture, which passes preflight.
    #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: Data([0x00, 0x01, 0x02, 0x03])) == nil)
    #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: TestImageSupport.blueCirclePNG()) == nil)
  }

  @Test("non-finite / overflowing maximumDimension does not trap", .requiresHEICEncoder)
  func nonFiniteMaximumDimension() throws {
    for dim in [CGFloat.infinity, .greatestFiniteMagnitude, .nan] {
      let data = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: TestImageSupport.blueCirclePNG(), contentIdentifier: "dim-test", maximumDimension: dim)
      #expect(!data.isEmpty)
    }
  }
}
#endif
