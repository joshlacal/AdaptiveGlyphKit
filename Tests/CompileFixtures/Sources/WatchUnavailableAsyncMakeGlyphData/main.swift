import AdaptiveGlyphKit
import Foundation

func mustBeUnavailable(_ data: Data) async {
  _ = await AdaptiveImageGlyphForge.makeGlyph(
    imageData: data,
    contentIdentifier: "watch-negative",
    cache: AdaptiveGlyphCache())
}
