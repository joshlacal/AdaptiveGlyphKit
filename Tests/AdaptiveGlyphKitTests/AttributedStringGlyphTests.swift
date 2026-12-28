import CoreGraphics
import SwiftUI
import Testing

@testable import AdaptiveGlyphKit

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

    @Test("convenience produces a glyph run on success", .requiresHEICEncoder)
    func convenienceProducesGlyph() {
      let s = AttributedString.adaptiveImageGlyph(
        from: TestImageSupport.blueCirclePNG(),
        contentIdentifier: "CAFE0001-0000-4AAA-8BBB-000000000001",
        accessibilityDescription: "cat",
        fallback: ":blobcat:")
      // Success path yields the single-character glyph run, not the fallback.
      #expect(String(s.characters) == "\u{FFFC}")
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
