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

  /// Asynchronously validate and build an inline adaptive image glyph from
  /// previously forged image content off `@MainActor`, falling back to readable
  /// text if cancelled or rejected.
  ///
  /// When `cache` is provided, validated bytes are cached by the content's
  /// `contentIdentifier`. This is the watchOS-supported asynchronous
  /// consume-and-render path.
  public static func adaptiveImageGlyph(
    imageContent: Data,
    fallback: String,
    cache: AdaptiveGlyphCache?
  ) async -> AttributedString {
    guard !Task.isCancelled else { return AttributedString(fallback) }
    guard
      !imageContent.isEmpty,
      imageContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount
    else {
      return AttributedString(fallback)
    }
    if let cache {
      let digest = AdaptiveGlyphCache.digest(for: imageContent)
      if let hit = await cache.validatedEntry(matching: imageContent, digest: digest) {
        if let cachedRun = hit.attributedString {
          return cachedRun
        }
        let glyph: NSAdaptiveImageGlyph
        if let cachedGlyph = hit.glyph {
          glyph = cachedGlyph
        } else {
          guard
            !Task.isCancelled,
            let parsed = await AdaptiveImageGlyphForge.makeSystemGlyphOnWorkerPool(
              imageContent: imageContent)
          else {
            return AttributedString(fallback)
          }
          glyph = parsed
        }
        AdaptiveImageGlyphForge.onStage?(.beforeAttributedStringBridge)
        guard
          !Task.isCancelled,
          let run = AttributedString(adaptiveImageGlyph: glyph)
        else {
          return AttributedString(fallback)
        }
        await cache.attachParsedArtifacts(
          glyph: glyph,
          attributedString: run,
          for: hit.key,
          matching: imageContent)
        return run
      }

      let stageHandler = AdaptiveImageGlyphForge.onStage
      guard
        let validation = try? await GlyphWorkerPool.shared.run({ cancellation in
          stageHandler?(.beforeValidation)
          try cancellation.checkCancellation()
          return AdaptiveImageGlyphContentValidator.validate(imageContent)
        }),
        validation.isValid
      else {
        return AttributedString(fallback)
      }
      guard
        !Task.isCancelled,
        let glyph = await AdaptiveImageGlyphForge.makeSystemGlyphOnWorkerPool(
          imageContent: imageContent)
      else {
        return AttributedString(fallback)
      }
      AdaptiveImageGlyphForge.onStage?(.beforeAttributedStringBridge)
      guard
        !Task.isCancelled,
        let run = AttributedString(adaptiveImageGlyph: glyph)
      else {
        return AttributedString(fallback)
      }
      if let contentIdentifier = validation.contentIdentifier {
        await cache.storeValidated(
          imageContent,
          digest: digest,
          glyph: glyph,
          attributedString: run,
          for: AdaptiveGlyphCache.Key(
            contentIdentifier: contentIdentifier,
            accessibilityDescription: validation.accessibilityDescription))
      }
      return run
    }

    guard
      let glyph = await AdaptiveImageGlyphForge.makeGlyph(
        imageContent: imageContent,
        cache: nil)
    else {
      return AttributedString(fallback)
    }
    AdaptiveImageGlyphForge.onStage?(.beforeAttributedStringBridge)
    guard
      !Task.isCancelled,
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
  /// ImageIO decodes the data and normalizes EXIF orientation without
  /// upscaling. The longer-edge default is 512 pixels and hard-clamps at 1,024.
  /// Decode, resize, encode, validate, parse, and bridge work is synchronous;
  /// call this outside SwiftUI `body`, or prefer the `async` overload with
  /// ``AdaptiveGlyphCache`` inside a SwiftUI `.task` modifier:
  ///
  /// ```swift
  /// struct GlyphRow: View {
  ///   let pngData: Data
  ///   let stableID: String
  ///   let cache: AdaptiveGlyphCache
  ///   @State private var renderedGlyph = AttributedString(":blobcat:")
  ///
  ///   var body: some View {
  ///     Text(renderedGlyph)
  ///       .task(id: stableID) {
  ///         renderedGlyph = await .adaptiveImageGlyph(
  ///           from: pngData,
  ///           contentIdentifier: stableID,
  ///           accessibilityDescription: "A round blue cat",
  ///           fallback: ":blobcat:",
  ///           cache: cache)
  ///       }
  ///   }
  /// }
  /// ```
  ///
  /// Source-image forging is compile-time unavailable on watchOS.
  ///
  /// - Parameters:
  ///   - imageData: Any image data decodable by ImageIO.
  ///   - contentIdentifier: A stable, unique identifier (the glyph cache key).
  ///   - accessibilityDescription: Explicit accessibility text for the glyph.
  ///     When `nil` or whitespace-only (and `isDecorative` is `false`), the
  ///     trimmed `fallback` text is used as the VoiceOver label.
  ///   - isDecorative: Pass `true` to intentionally omit TIFF `ImageDescription`
  ///     and create an unlabeled decorative inline glyph. Defaults to `false`.
  ///   - fallback: Text to render if a glyph can't be produced, and the default
  ///     VoiceOver label when `accessibilityDescription` is omitted and
  ///     `isDecorative` is `false`.
  ///   - maximumDimension: Longer-edge pixel cap for the source image.
  ///   - compressionQuality: Lossy HEIC compression quality (`0.0...1.0`),
  ///     defaulting to ``AdaptiveImageGlyphForge/defaultCompressionQuality``.
  ///   - identifierPolicy: Controls how TIFF `DocumentName` is derived from
  ///     `contentIdentifier`, defaulting to
  ///     ``AdaptiveImageGlyphForge/IdentifierPolicy/descriptionScoped``.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func adaptiveImageGlyph(
    from imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    isDecorative: Bool = false,
    fallback: String,
    maximumDimension: CGFloat = AdaptiveImageGlyphForge.defaultMaximumDimension,
    compressionQuality: CGFloat = AdaptiveImageGlyphForge.defaultCompressionQuality,
    identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy = .descriptionScoped
  ) -> AttributedString {
    let effectiveDescription = resolvedAccessibilityDescription(
      explicit: accessibilityDescription,
      fallback: fallback,
      isDecorative: isDecorative)
    guard
      let glyph = AdaptiveImageGlyphForge.makeGlyph(
        imageData: imageData,
        contentIdentifier: contentIdentifier,
        accessibilityDescription: effectiveDescription,
        maximumDimension: maximumDimension,
        compressionQuality: compressionQuality,
        identifierPolicy: identifierPolicy),
      let run = AttributedString(adaptiveImageGlyph: glyph)
    else {
      return AttributedString(fallback)
    }
    return run
  }

  /// Asynchronously forge an inline adaptive image glyph from image data off
  /// `@MainActor`, **falling back to readable text** if cancelled or if
  /// decoding, encoding, preflight, system acceptance, or attribution fails.
  ///
  /// This is the recommended SwiftUI entry point: invoke it from `.task` with a
  /// shared ``AdaptiveGlyphCache`` so decoding and HEIC encoding never block
  /// `@MainActor` and repeated `contentIdentifier` lookups coalesce and reuse
  /// cached bytes.
  ///
  /// ```swift
  /// struct GlyphRow: View {
  ///   let pngData: Data
  ///   let stableID: String
  ///   let cache: AdaptiveGlyphCache
  ///   @State private var renderedGlyph = AttributedString(":blobcat:")
  ///
  ///   var body: some View {
  ///     Text(renderedGlyph)
  ///       .task(id: stableID) {
  ///         renderedGlyph = await .adaptiveImageGlyph(
  ///           from: pngData,
  ///           contentIdentifier: stableID,
  ///           accessibilityDescription: "A round blue cat",
  ///           fallback: ":blobcat:",
  ///           cache: cache)
  ///       }
  ///   }
  /// }
  /// ```
  ///
  /// Source-image forging is compile-time unavailable on watchOS.
  ///
  /// - Parameters:
  ///   - imageData: Any image data decodable by ImageIO.
  ///   - contentIdentifier: A stable, unique identifier (the glyph cache key).
  ///   - accessibilityDescription: Explicit accessibility text for the glyph.
  ///     When `nil` or whitespace-only (and `isDecorative` is `false`), the
  ///     trimmed `fallback` text is used as the VoiceOver label.
  ///   - isDecorative: Pass `true` to intentionally omit TIFF `ImageDescription`
  ///     and create an unlabeled decorative inline glyph. Defaults to `false`.
  ///   - fallback: Text to render if a glyph can't be produced or the task is
  ///     cancelled, and the default VoiceOver label when
  ///     `accessibilityDescription` is omitted and `isDecorative` is `false`.
  ///   - maximumDimension: Longer-edge pixel cap for the source image.
  ///   - compressionQuality: Lossy HEIC compression quality (`0.0...1.0`),
  ///     defaulting to ``AdaptiveImageGlyphForge/defaultCompressionQuality``.
  ///   - identifierPolicy: Controls how TIFF `DocumentName` is derived from
  ///     `contentIdentifier`, defaulting to
  ///     ``AdaptiveImageGlyphForge/IdentifierPolicy/descriptionScoped``.
  ///   - cache: Optional ``AdaptiveGlyphCache`` for bounded LRU caching and
  ///     in-flight deduplication. Pass `cache: nil` to run asynchronously
  ///     without caching.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func adaptiveImageGlyph(
    from imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    isDecorative: Bool = false,
    fallback: String,
    maximumDimension: CGFloat = AdaptiveImageGlyphForge.defaultMaximumDimension,
    compressionQuality: CGFloat = AdaptiveImageGlyphForge.defaultCompressionQuality,
    identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy = .descriptionScoped,
    cache: AdaptiveGlyphCache?
  ) async -> AttributedString {
    guard !Task.isCancelled else { return AttributedString(fallback) }
    let effectiveDescription = resolvedAccessibilityDescription(
      explicit: accessibilityDescription,
      fallback: fallback,
      isDecorative: isDecorative)
    if let cache {
      guard
        let normalizedIdentifier = try? AdaptiveImageGlyphForge.normalizedContentIdentifier(
          contentIdentifier)
      else {
        return AttributedString(fallback)
      }
      let encodedIdentifier = AdaptiveImageGlyphForge.encodedContentIdentifier(
        normalizedIdentifier: normalizedIdentifier,
        normalizedDescription: effectiveDescription,
        identifierPolicy: identifierPolicy)
      let maximumPixelDimension = AdaptiveImageGlyphForge.normalizedPixelDimension(
        maximumDimension)
      let normalizedQuality = AdaptiveImageGlyphForge.normalizedCompressionQuality(
        compressionQuality)
      let key = AdaptiveGlyphCache.Key(
        contentIdentifier: normalizedIdentifier,
        maximumPixelDimension: maximumPixelDimension,
        accessibilityDescription: effectiveDescription,
        compressionQuality: normalizedQuality,
        identifierPolicy: identifierPolicy)
      if let cachedRun = await cache.attributedString(for: key) {
        return cachedRun
      }
      guard
        let resolved = await AdaptiveImageGlyphForge.resolvedGlyph(
          imageData: imageData,
          encodedIdentifier: encodedIdentifier,
          normalizedDescription: effectiveDescription,
          maximumPixelDimension: maximumPixelDimension,
          normalizedQuality: normalizedQuality,
          key: key,
          cache: cache)
      else {
        return AttributedString(fallback)
      }
      AdaptiveImageGlyphForge.onStage?(.beforeAttributedStringBridge)
      guard
        !Task.isCancelled,
        let run = AttributedString(adaptiveImageGlyph: resolved.glyph)
      else {
        return AttributedString(fallback)
      }
      await cache.attachAttributedString(run, for: key, matching: resolved.data)
      return run
    }

    guard
      let glyph = await AdaptiveImageGlyphForge.makeGlyph(
        imageData: imageData,
        contentIdentifier: contentIdentifier,
        accessibilityDescription: effectiveDescription,
        maximumDimension: maximumDimension,
        compressionQuality: compressionQuality,
        identifierPolicy: identifierPolicy,
        cache: nil)
    else {
      return AttributedString(fallback)
    }
    AdaptiveImageGlyphForge.onStage?(.beforeAttributedStringBridge)
    guard
      !Task.isCancelled,
      let run = AttributedString(adaptiveImageGlyph: glyph)
    else {
      return AttributedString(fallback)
    }
    return run
  }

  private static func resolvedAccessibilityDescription(
    explicit: String?,
    fallback: String,
    isDecorative: Bool
  ) -> String? {
    guard !isDecorative else { return nil }
    return AdaptiveImageGlyphForge.normalizedAccessibilityDescription(explicit)
      ?? AdaptiveImageGlyphForge.normalizedAccessibilityDescription(fallback)
  }
}
