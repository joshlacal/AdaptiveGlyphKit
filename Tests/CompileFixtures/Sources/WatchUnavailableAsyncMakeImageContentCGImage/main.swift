import AdaptiveGlyphKit
import CoreGraphics

func mustBeUnavailable(_ image: CGImage) async throws {
  _ = try await AdaptiveImageGlyphForge.makeImageContent(
    cgImage: image,
    contentIdentifier: "watch-negative",
    cache: AdaptiveGlyphCache())
}
