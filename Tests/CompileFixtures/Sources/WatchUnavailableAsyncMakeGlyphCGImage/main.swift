import AdaptiveGlyphKit
import CoreGraphics

func mustBeUnavailable(_ image: CGImage) async {
  _ = await AdaptiveImageGlyphForge.makeGlyph(
    cgImage: image,
    contentIdentifier: "watch-negative",
    cache: AdaptiveGlyphCache())
}
