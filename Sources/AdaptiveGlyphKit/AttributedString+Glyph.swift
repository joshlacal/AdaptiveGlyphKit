import Foundation

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

extension AttributedString {

  /// The object-replacement character a glyph run substitutes for. Adaptive
  /// image glyphs render *only* over this character.
  public static let glyphPlaceholder = "\u{FFFC}"

  /// A single-character attributed run that renders `glyph` inline.
  ///
  /// The run's character is `\u{FFFC}` (the object-replacement character) — the
  /// only character an adaptive image glyph renders over. Accessibility text
  /// comes from the glyph's own `contentDescription`. SwiftUI `Text`,
  /// `UITextView`, and (with `importsGraphics`) `NSTextView` render it inline,
  /// sized to the surrounding font.
  ///
  /// Fails (returns `nil`) if the glyph attribute cannot be bridged into an
  /// `AttributedString` — so callers can substitute readable text rather than an
  /// invisible placeholder.
  ///
  /// Bridging is synchronous. Build and cache reusable attributed values outside
  /// SwiftUI `body` and other rendering callbacks.
  public init?(adaptiveImageGlyph glyph: NSAdaptiveImageGlyph) {
    let ns = NSMutableAttributedString(string: AttributedString.glyphPlaceholder)
    ns.addAttribute(
      .adaptiveImageGlyph, value: glyph,
      range: NSRange(location: 0, length: (AttributedString.glyphPlaceholder as NSString).length))
    #if canImport(UIKit)
      guard let bridged = try? AttributedString(ns, including: \.uiKit) else { return nil }
    #elseif canImport(AppKit)
      guard let bridged = try? AttributedString(ns, including: \.appKit) else { return nil }
    #else
      return nil
    #endif
    self = bridged
  }

  /// Build an inline adaptive image glyph from previously forged image content,
  /// falling back to readable text if the content or attribution is rejected.
  ///
  /// The content passes the same bounded preflight as
  /// ``AdaptiveImageGlyphForge/makeGlyph(imageContent:)`` before glyph parsing.
  /// Validation, parsing, and attributed-string bridging are synchronous; cache
  /// reusable values outside SwiftUI `body`. This is the watchOS-supported
  /// consume-and-render path.
  public static func adaptiveImageGlyph(
    imageContent: Data,
    fallback: String
  ) -> AttributedString {
    guard
      let glyph = AdaptiveImageGlyphForge.makeGlyph(imageContent: imageContent),
      let run = AttributedString(adaptiveImageGlyph: glyph)
    else {
      return AttributedString(fallback)
    }
    return run
  }

  /// Forge an inline adaptive image glyph from image data, **falling back to
  /// readable text** whenever anything fails (decoding, encoding, preflight,
  /// system acceptance, or attribution).
  ///
  /// This is the recommended high-level entry point: it always returns a usable
  /// `AttributedString`, never an invisible placeholder.
  /// ImageIO decodes the data and normalizes EXIF orientation without
  /// upscaling. The longer-edge default is 512 pixels and hard-clamps at 1,024.
  /// Decode, resize, encode, validate, parse, and bridge work is synchronous;
  /// call this outside SwiftUI `body`. Source-image forging is compile-time
  /// unavailable on watchOS.
  ///
  /// ```swift
  /// Text(.adaptiveImageGlyph(
  ///   from: pngData,
  ///   contentIdentifier: stableID,
  ///   accessibilityDescription: "A round blue cat",
  ///   fallback: ":blobcat:"))
  /// ```
  ///
  /// - Parameters:
  ///   - imageData: Any image data decodable by ImageIO.
  ///   - contentIdentifier: A stable, unique identifier (the glyph cache key).
  ///   - accessibilityDescription: Accessibility text for the glyph.
  ///   - fallback: Text to render if a glyph can't be produced.
  ///   - maximumDimension: Longer-edge pixel cap for the source image.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func adaptiveImageGlyph(
    from imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    fallback: String,
    maximumDimension: CGFloat = AdaptiveImageGlyphForge.defaultMaximumDimension
  ) -> AttributedString {
    guard
      let glyph = AdaptiveImageGlyphForge.makeGlyph(
        imageData: imageData,
        contentIdentifier: contentIdentifier,
        accessibilityDescription: accessibilityDescription,
        maximumDimension: maximumDimension),
      let run = AttributedString(adaptiveImageGlyph: glyph)
    else {
      return AttributedString(fallback)
    }
    return run
  }
}
