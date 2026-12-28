import AdaptiveGlyphKit
import Foundation

func compileSupportedWatchSurface(_ data: Data) {
  if let glyph = AdaptiveImageGlyphForge.makeGlyph(imageContent: data) {
    _ = AttributedString(adaptiveImageGlyph: glyph)
  }
  _ = AttributedString.adaptiveImageGlyph(
    imageContent: data,
    fallback: ":blue-circle:")
}

func compileSupportedAsyncWatchSurface(_ data: Data) async {
  let cache = AdaptiveGlyphCache()
  _ = await cache.insert(data, for: .init(contentIdentifier: "watch-supported"))
  _ = await cache.imageContent(for: "watch-supported")
  if let glyph = await AdaptiveImageGlyphForge.makeGlyph(imageContent: data, cache: cache) {
    _ = AttributedString(adaptiveImageGlyph: glyph)
  }
  _ = await AttributedString.adaptiveImageGlyph(
    imageContent: data,
    fallback: ":blue-circle:",
    cache: cache)
  await cache.removeAll()
}
