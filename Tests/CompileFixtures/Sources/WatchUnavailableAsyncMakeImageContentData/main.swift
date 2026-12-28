import AdaptiveGlyphKit
import Foundation

func mustBeUnavailable(_ data: Data) async throws {
  _ = try await AdaptiveImageGlyphForge.makeImageContent(
    imageData: data,
    contentIdentifier: "watch-negative",
    cache: AdaptiveGlyphCache())
}
