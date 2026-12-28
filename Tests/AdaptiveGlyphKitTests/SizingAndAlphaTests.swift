import CoreGraphics
import ImageIO
import Testing

@testable import AdaptiveGlyphKit

#if !os(watchOS)
  @Suite("Sizing & transparency")
  struct SizingAndAlphaTests {

    /// Forged glyph content must keep an alpha channel and a transparent corner —
    /// emoji have transparent backgrounds, so a flattened box would be a bug.
    @Test("forged content preserves transparency", .requiresHEICEncoder)
    func preservesAlpha() throws {
      // blueCirclePNG() draws a blue circle on a transparent background.
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: TestImageSupport.blueCirclePNG(size: 256),
        contentIdentifier: "alpha-test")
      let source = try #require(CGImageSourceCreateWithData(content as CFData, nil))
      let cg = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

      let hasAlpha = ![.none, .noneSkipLast, .noneSkipFirst].contains(cg.alphaInfo)
      #expect(
        hasAlpha, "forged HEIC dropped its alpha channel (alphaInfo=\(cg.alphaInfo.rawValue))")

      // Sample the top-left corner — should be (near) transparent.
      let cornerAlpha = TestImageSupport.topLeftCornerAlpha(of: cg)
      #expect(cornerAlpha < 40, "expected a transparent corner, got alpha=\(cornerAlpha)")
    }

    #if os(iOS)
      /// One representation should scale to different point sizes (not just inline).
      @Test("a single representation scales across point sizes", .requiresHEICEncoder)
      @MainActor
      func scalesAcrossSizes() throws {
        let glyph = try #require(
          AdaptiveImageGlyphForge.makeGlyph(
            imageData: TestImageSupport.blueCirclePNG(size: 256),
            contentIdentifier: "size-test"))
        let run = try #require(AttributedString(adaptiveImageGlyph: glyph))

        let small = renderedGlyphPixels(run, pointSize: 17, box: CGSize(width: 60, height: 40))
        let large = renderedGlyphPixels(run, pointSize: 120, box: CGSize(width: 240, height: 200))
        // The glyph should occupy meaningfully more pixels at the larger size.
        #expect(small > 50, "glyph did not render small (px=\(small))")
        #expect(large > small * 4, "glyph did not scale up (small=\(small), large=\(large))")
      }

      @MainActor
      private func renderedGlyphPixels(_ run: AttributedString, pointSize: CGFloat, box: CGSize)
        -> Int
      {
        let renderer = ImageRenderer(
          content: swiftUIText(run).font(.system(size: pointSize)).frame(
            width: box.width, height: box.height))
        renderer.scale = 1
        guard let cg = renderer.cgImage else { return -1 }
        return TestImageSupport.chromaticPixelCount(in: cg)
      }
    #endif
  }

  #if os(iOS)
    import SwiftUI
    private func swiftUIText(_ s: AttributedString) -> Text { Text(s) }
  #endif
#endif
