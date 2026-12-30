import CoreGraphics
import ImageIO
import SwiftUI
import Testing

@testable import AdaptiveGlyphKit

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

@Suite("AttributedString+Glyph")
@MainActor
struct AttributedStringGlyphTests {

  #if !os(watchOS)
    private func sampleGlyph() throws -> NSAdaptiveImageGlyph {
      try TestImageSupport.sampleGlyph(
        contentIdentifier: "9A11B2C3-0000-4DDD-8EEE-abcdefabcdef",
        accessibilityDescription: "sample")
    }

    @Test("uses the object-replacement character as its single glyph run", .requiresHEICEncoder)
    func usesObjectReplacementCharacter() throws {
      let s = try #require(AttributedString(adaptiveImageGlyph: try sampleGlyph()))
      #expect(String(s.characters) == "\u{FFFC}")
    }

    @Test("convenience returns readable fallback text on failure")
    func convenienceFallsBackToText() {
      let s = AttributedString.adaptiveImageGlyph(
        from: Data([0x00, 0x01, 0x02, 0x03]),  // not an image
        contentIdentifier: "x",
        fallback: ":blobcat:")
      #expect(String(s.characters) == ":blobcat:")
    }

    private func extractGlyph(from attributed: AttributedString) throws -> NSAdaptiveImageGlyph {
      #if canImport(UIKit) || canImport(AppKit)
        let bridged = NSAttributedString(attributed)
        try #require(bridged.length > 0)
        return try #require(
          bridged.attribute(.adaptiveImageGlyph, at: 0, effectiveRange: nil)
            as? NSAdaptiveImageGlyph)
      #else
        Issue.record("Unsupported platform for AttributedString glyph bridging")
        throw GlyphForgeError.encodingFailed
      #endif
    }

    private func tiffImageDescription(from imageContent: Data) throws -> String? {
      let source = try #require(CGImageSourceCreateWithData(imageContent as CFData, nil))
      let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
      return tiff[kCGImagePropertyTIFFImageDescription] as? String
    }

    @Test("convenience produces a glyph run on success", .requiresHEICEncoder)
    func convenienceProducesGlyph() throws {
      let s = AttributedString.adaptiveImageGlyph(
        from: TestImageSupport.blueCirclePNG(),
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000001",
        accessibilityDescription: "cat",
        fallback: ":blobcat:")
      // Success path yields the single-character glyph run, not the fallback.
      #expect(String(s.characters) == "\u{FFFC}")
      let glyph = try extractGlyph(from: s)
      #expect(glyph.contentDescription == "cat")
    }

    @Test(
      "sync and async convenience default VoiceOver label to trimmed fallback",
      .requiresHEICEncoder)
    func convenienceDefaultsDescriptionToTrimmedFallback() async throws {
      let png = TestImageSupport.blueCirclePNG()
      let syncRun = AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000010",
        fallback: "  :blobcat: \n")
      #expect(String(syncRun.characters) == "\u{FFFC}")
      let syncGlyph = try extractGlyph(from: syncRun)
      #expect(syncGlyph.contentDescription == ":blobcat:")

      let cache = AdaptiveGlyphCache()
      let asyncRun = await AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000011",
        fallback: "  :async-cat: \t",
        cache: cache)
      #expect(String(asyncRun.characters) == "\u{FFFC}")
      let asyncGlyph = try extractGlyph(from: asyncRun)
      #expect(asyncGlyph.contentDescription == ":async-cat:")
      #expect(
        await cache.imageContent(
          for: "CAFE0001-0000-4AAA-8BBB-000000000011",
          maximumDimension: AdaptiveImageGlyphForge.defaultMaximumDimension,
          accessibilityDescription: ":async-cat:") != nil)

      // Blank explicit description also falls back to trimmed fallback when not decorative.
      let blankExplicitRun = AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000012",
        accessibilityDescription: "   \n ",
        fallback: "  :fallback-cat:  ")
      let blankExplicitGlyph = try extractGlyph(from: blankExplicitRun)
      #expect(blankExplicitGlyph.contentDescription == ":fallback-cat:")
    }

    @Test(
      "sync and async decorative option omits TIFF ImageDescription and produces an unlabeled glyph",
      .requiresHEICEncoder)
    func convenienceDecorativeOmitsImageDescription() async throws {
      let png = TestImageSupport.blueCirclePNG()
      let syncDecorative = AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000020",
        isDecorative: true,
        fallback: ":blobcat:")
      #expect(String(syncDecorative.characters) == "\u{FFFC}")
      let syncGlyph = try extractGlyph(from: syncDecorative)
      #expect(syncGlyph.contentDescription.isEmpty)
      #expect(try tiffImageDescription(from: syncGlyph.imageContent) == nil)

      let cache = AdaptiveGlyphCache()
      let asyncDecorative = await AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000021",
        isDecorative: true,
        fallback: ":blobcat:",
        cache: cache)
      #expect(String(asyncDecorative.characters) == "\u{FFFC}")
      let asyncGlyph = try extractGlyph(from: asyncDecorative)
      #expect(asyncGlyph.contentDescription.isEmpty)
      #expect(try tiffImageDescription(from: asyncGlyph.imageContent) == nil)
      #expect(
        await cache.imageContent(
          for: "CAFE0001-0000-4AAA-8BBB-000000000021",
          maximumDimension: AdaptiveImageGlyphForge.defaultMaximumDimension,
          accessibilityDescription: nil) != nil)

      // Decorative glyphs still fall back to readable text on failure.
      let decorativeFailure = AttributedString.adaptiveImageGlyph(
        from: Data([0x00, 0x01, 0x02, 0x03]),
        contentIdentifier: "decorative-failure",
        isDecorative: true,
        fallback: ":blobcat:")
      #expect(String(decorativeFailure.characters) == ":blobcat:")
    }
  #endif

  @Test("pre-forged convenience returns readable fallback text on failure")
  func preForgedConvenienceFallsBackToText() {
    let s = AttributedString.adaptiveImageGlyph(
      imageContent: Data([0x00, 0x01, 0x02, 0x03]),
      fallback: ":blobcat:")
    #expect(String(s.characters) == ":blobcat:")
  }

  #if !os(watchOS)
    @Test("pre-forged convenience produces a glyph run on success", .requiresHEICEncoder)
    func preForgedConvenienceProducesGlyph() throws {
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: TestImageSupport.blueCirclePNG(),
        contentIdentifier: "CAFE0002-0000-4AAA-8BBB-000000000002",
        accessibilityDescription: "cat")
      let s = AttributedString.adaptiveImageGlyph(
        imageContent: content,
        fallback: ":blobcat:")
      #expect(String(s.characters) == "\u{FFFC}")
    }
  #endif

  // ImageRenderer rasterizes adaptive image glyphs on iOS but not on macOS;
  // macOS rendering is covered by `AppKitRenderTests` (NSTextView) instead.
  #if os(iOS)
    @Test("SwiftUI Text renders the glyph inline", .requiresHEICEncoder)
    func rendersInSwiftUIText() throws {
      let glyphString = try #require(AttributedString(adaptiveImageGlyph: try sampleGlyph()))
      let plain = coloredPixels(of: Text(AttributedString("\u{FFFC}")).font(.system(size: 40)))
      let withGlyph = coloredPixels(of: Text(glyphString).font(.system(size: 40)))
      #expect(
        withGlyph > plain + 300,
        "expected the glyph to render (glyph=\(withGlyph) px, plain=\(plain) px)")
    }

    /// Rasterize a view and count chromatic (colored, non-transparent) pixels.
    private func coloredPixels(of view: some View) -> Int {
      let renderer = ImageRenderer(content: view.frame(width: 120, height: 60).background(.white))
      renderer.scale = 2
      guard let cg = renderer.cgImage else { return -1 }
      return TestImageSupport.chromaticPixelCount(in: cg)
    }
  #endif
}
