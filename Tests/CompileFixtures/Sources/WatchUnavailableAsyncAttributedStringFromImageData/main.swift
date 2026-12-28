import AdaptiveGlyphKit
import Foundation

func mustBeUnavailable(_ data: Data) async {
  _ = await AttributedString.adaptiveImageGlyph(
    from: data,
    contentIdentifier: "watch-negative",
    fallback: ":blue-circle:",
    cache: AdaptiveGlyphCache())
}
