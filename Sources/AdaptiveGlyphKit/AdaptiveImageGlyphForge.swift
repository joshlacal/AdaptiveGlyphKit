import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// Errors thrown while encoding glyph image content.
public enum GlyphForgeError: Error, Equatable, Sendable {
  /// The provided data/image could not be decoded by ImageIO.
  case cannotDecodeImage
  /// The provided content identifier was empty or whitespace-only.
  case invalidContentIdentifier
  /// HEIC encoding of the glyph image content failed.
  case encodingFailed
  /// Encoded output exceeds the package's bounded consumer policy.
  case outputExceedsConsumerLimits
}

/// Turns arbitrary images into `NSAdaptiveImageGlyph` content.
///
/// `NSAdaptiveImageGlyph` normally only accepts image data the system itself
/// produced (Genmoji, system stickers). This type reproduces the minimal shape
/// that `NSAdaptiveImageGlyph(imageContent:)` accepts — a single-representation
/// HEIC whose TIFF `DocumentName` carries the identifier and `ImageDescription`
/// the accessibility text — so existing artwork can be rendered inline as an
/// adaptive image glyph.
///
/// - Important: This is an **experimental compatibility bridge**. The acceptance
///   criteria are undocumented, and this produces a *single* HEIC representation
///   rather than the full multi-resolution content Apple's own tooling emits.
///   Glyph builders return `nil` (never trap) when the OS rejects the data;
///   always treat `nil` as "fall back to text".
///
/// Source-image entry points are compile-time unavailable on watchOS. Forge on
/// an encoding-capable platform and transfer the bounded `imageContent` bytes
/// for watchOS consumption. Decode, resize, encode, validate, and glyph parsing
/// are synchronous operations; prepare or cache their results away from UI
/// rendering callbacks.
public enum AdaptiveImageGlyphForge {

  /// Controls how forged TIFF `DocumentName` (`NSAdaptiveImageGlyph.contentIdentifier`)
  /// values are derived from a caller-supplied `contentIdentifier`.
  public enum IdentifierPolicy: Hashable, Sendable {
    /// Scopes the encoded TIFF `DocumentName` to the normalized accessibility
    /// description using a deterministic SHA-256 digest suffix.
    ///
    /// `NSAdaptiveImageGlyph` interns metadata (including `contentDescription`)
    /// process-wide by `contentIdentifier`. Scoping the encoded identifier by
    /// description prevents stale descriptions from being reused across glyphs
    /// that share a logical identifier, without embedding raw alt text in the
    /// identifier. Unlabeled glyphs (`accessibilityDescription == nil`) keep
    /// the trimmed base identifier.
    case descriptionScoped

    /// Writes the trimmed `contentIdentifier` verbatim into TIFF `DocumentName`.
    ///
    /// Select this policy only when you need to inspect or serialize the exact
    /// `contentIdentifier` string in forged bytes and accept process-wide
    /// description interning semantics.
    case exact
  }

  /// Default maximum pixel dimension for the longer edge of forged glyph content.
  /// Adaptive image glyphs render at text size, so a modest cap keeps memory and
  /// CPU bounded for large or remote source images.
  public static let defaultMaximumDimension: CGFloat = 512

  /// Maximum accepted byte count for pre-forged adaptive image glyph content.
  public static let maximumImageContentByteCount: Int = 1_048_576

  /// Maximum accepted pixel dimension for each forged glyph representation.
  public static let maximumForgePixelDimension: CGFloat = 1_024

  /// Default lossy HEIC compression quality used when encoding glyph content.
  public static let defaultCompressionQuality: CGFloat = 0.8

  // MARK: Image content (HEIC bytes)

  /// Encode glyph image content from source image data.
  ///
  /// ImageIO decodes the data, normalizes EXIF orientation, and downsamples
  /// without upscaling. The longer-edge default is 512 pixels, and every caller
  /// value is hard-clamped to the shared 1,024-pixel forge ceiling. Compression
  /// quality defaults to ``defaultCompressionQuality`` and is clamped to
  /// `0.0...1.0`. By default (`identifierPolicy == .descriptionScoped`), the
  /// encoded TIFF `DocumentName` is isolated by normalized
  /// `accessibilityDescription` using a deterministic SHA-256 digest so
  /// `NSAdaptiveImageGlyph` does not reuse stale descriptions process-wide.
  /// Pass ``IdentifierPolicy/exact`` to write the trimmed `contentIdentifier`
  /// verbatim. This synchronous source-image API is compile-time unavailable
  /// on watchOS.
  ///
  /// - Throws: ``GlyphForgeError/invalidContentIdentifier``,
  ///   ``GlyphForgeError/cannotDecodeImage``, ``GlyphForgeError/encodingFailed``,
  ///   or ``GlyphForgeError/outputExceedsConsumerLimits``.
  /// - Returns: HEIC bytes suitable for `NSAdaptiveImageGlyph(imageContent:)`.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeImageContent(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped
  ) throws -> Data {
    let normalizedIdentifier = try normalizedContentIdentifier(contentIdentifier)
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    return try encodeImageContent(
      imageData: imageData,
      contentIdentifier: encodedIdentifier,
      accessibilityDescription: normalizedDescription,
      maximumPixelDimension: normalizedPixelDimension(maximumDimension),
      compressionQuality: compressionQuality,
      cancellation: nil,
      stageHandler: nil)
  }

  /// Asynchronously encode glyph image content from source image data off
  /// `@MainActor`.
  ///
  /// ImageIO decoding, EXIF orientation normalization, resizing, HEIC encoding,
  /// and structural validation run on a bounded background worker queue with
  /// cancellation checkpoints before each expensive stage. Compression quality
  /// defaults to ``defaultCompressionQuality`` and is clamped to `0.0...1.0`.
  /// Pass `cache:` (either a shared ``AdaptiveGlyphCache`` or `nil`) to opt
  /// into this `async` overload without shadowing synchronous calls inside
  /// `async` contexts. When `cache` is provided, validated bytes are cached by
  /// normalized `contentIdentifier`, normalized pixel dimension, normalized
  /// `accessibilityDescription`, normalized `compressionQuality`, and
  /// `identifierPolicy`, and concurrent requests for the same key are
  /// coalesced.
  ///
  /// This source-image API is compile-time unavailable on watchOS.
  ///
  /// - Throws: `CancellationError`, ``GlyphForgeError/invalidContentIdentifier``,
  ///   ``GlyphForgeError/cannotDecodeImage``, ``GlyphForgeError/encodingFailed``,
  ///   or ``GlyphForgeError/outputExceedsConsumerLimits``.
  /// - Returns: HEIC bytes suitable for `NSAdaptiveImageGlyph(imageContent:)`.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeImageContent(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped,
    cache: AdaptiveGlyphCache?
  ) async throws -> Data {
    try Task.checkCancellation()
    let normalizedIdentifier = try normalizedContentIdentifier(contentIdentifier)
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    let maximumPixelDimension = normalizedPixelDimension(maximumDimension)
    let normalizedQuality = normalizedCompressionQuality(compressionQuality)
    let stageHandler = Self.onStage
    let produce: @Sendable () async throws -> Data = {
      try await GlyphWorkerPool.shared.run { cancellation in
        try encodeImageContent(
          imageData: imageData,
          contentIdentifier: encodedIdentifier,
          accessibilityDescription: normalizedDescription,
          maximumPixelDimension: maximumPixelDimension,
          compressionQuality: normalizedQuality,
          cancellation: cancellation,
          stageHandler: stageHandler)
      }
    }
    if let cache {
      let key = AdaptiveGlyphCache.Key(
        contentIdentifier: normalizedIdentifier,
        maximumPixelDimension: maximumPixelDimension,
        accessibilityDescription: normalizedDescription,
        compressionQuality: normalizedQuality,
        identifierPolicy: identifierPolicy)
      return try await cache.cachedOrProduce(for: key, validateResult: false, produce: produce)
    }
    return try await produce()
  }

  /// Encode glyph image content from an already-decoded image.
  ///
  /// This path performs no EXIF work and never upscales. When the image exceeds
  /// the requested bound, it uses CoreGraphics to resize it. The longer-edge
  /// default is 512 pixels, and every caller value is hard-clamped to the shared
  /// 1,024-pixel forge ceiling. Compression quality defaults to
  /// ``defaultCompressionQuality`` and is clamped to `0.0...1.0`. By default
  /// (`identifierPolicy == .descriptionScoped`), the encoded TIFF
  /// `DocumentName` is isolated by normalized `accessibilityDescription`. This
  /// synchronous source-image API is compile-time unavailable on watchOS.
  ///
  /// - Throws: ``GlyphForgeError/invalidContentIdentifier``,
  ///   ``GlyphForgeError/encodingFailed``, or
  ///   ``GlyphForgeError/outputExceedsConsumerLimits``.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeImageContent(
    cgImage: CGImage,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped
  ) throws -> Data {
    let normalizedIdentifier = try normalizedContentIdentifier(contentIdentifier)
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    return try encodeImageContent(
      cgImage: cgImage,
      contentIdentifier: encodedIdentifier,
      accessibilityDescription: normalizedDescription,
      maximumPixelDimension: normalizedPixelDimension(maximumDimension),
      compressionQuality: compressionQuality,
      cancellation: nil,
      stageHandler: nil)
  }

  /// Asynchronously encode glyph image content from an already-decoded image
  /// off `@MainActor`.
  ///
  /// Resizing, HEIC encoding, and structural validation run on a bounded
  /// background worker queue with cancellation checkpoints before each
  /// expensive stage. Compression quality defaults to
  /// ``defaultCompressionQuality`` and is clamped to `0.0...1.0`. Pass `cache:`
  /// (either a shared ``AdaptiveGlyphCache`` or `nil`) to opt into this `async`
  /// overload without shadowing synchronous calls inside `async` contexts. When
  /// `cache` is provided, validated bytes are cached by normalized
  /// `contentIdentifier`, normalized pixel dimension, normalized
  /// `accessibilityDescription`, normalized `compressionQuality`, and
  /// `identifierPolicy`, and concurrent requests for the same key are coalesced.
  ///
  /// This source-image API is compile-time unavailable on watchOS.
  ///
  /// - Throws: `CancellationError`, ``GlyphForgeError/invalidContentIdentifier``,
  ///   ``GlyphForgeError/encodingFailed``, or
  ///   ``GlyphForgeError/outputExceedsConsumerLimits``.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeImageContent(
    cgImage: CGImage,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped,
    cache: AdaptiveGlyphCache?
  ) async throws -> Data {
    try Task.checkCancellation()
    let normalizedIdentifier = try normalizedContentIdentifier(contentIdentifier)
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    let maximumPixelDimension = normalizedPixelDimension(maximumDimension)
    let normalizedQuality = normalizedCompressionQuality(compressionQuality)
    let stageHandler = Self.onStage
    let produce: @Sendable () async throws -> Data = {
      try await GlyphWorkerPool.shared.run { cancellation in
        try encodeImageContent(
          cgImage: cgImage,
          contentIdentifier: encodedIdentifier,
          accessibilityDescription: normalizedDescription,
          maximumPixelDimension: maximumPixelDimension,
          compressionQuality: normalizedQuality,
          cancellation: cancellation,
          stageHandler: stageHandler)
      }
    }
    if let cache {
      let key = AdaptiveGlyphCache.Key(
        contentIdentifier: normalizedIdentifier,
        maximumPixelDimension: maximumPixelDimension,
        accessibilityDescription: normalizedDescription,
        compressionQuality: normalizedQuality,
        identifierPolicy: identifierPolicy)
      return try await cache.cachedOrProduce(for: key, validateResult: false, produce: produce)
    }
    return try await produce()
  }

  // MARK: Glyphs (nil on any failure)

  /// Forge an adaptive image glyph from source image data.
  ///
  /// ImageIO decodes the data and normalizes EXIF orientation before bounded
  /// encoding. The longer-edge default is 512 pixels and hard-clamps at 1,024;
  /// the image is never upscaled. Returns `nil` if decoding, encoding,
  /// preflight, or system acceptance fails. This synchronous source-image API
  /// is compile-time unavailable on watchOS.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeGlyph(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped
  ) -> NSAdaptiveImageGlyph? {
    guard
      let content = try? makeImageContent(
        imageData: imageData,
        contentIdentifier: contentIdentifier,
        accessibilityDescription: accessibilityDescription,
        maximumDimension: maximumDimension,
        compressionQuality: compressionQuality,
        identifierPolicy: identifierPolicy)
    else { return nil }
    return systemGlyph(imageContent: content)
  }

  /// Asynchronously forge an adaptive image glyph from source image data off
  /// `@MainActor`.
  ///
  /// Decoding, resizing, HEIC encoding, validation, and glyph construction run
  /// on a bounded background worker queue with cancellation checkpoints.
  /// Returns `nil` if the task is cancelled or if decoding, encoding,
  /// preflight, or system acceptance fails. This source-image API is
  /// compile-time unavailable on watchOS.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeGlyph(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped,
    cache: AdaptiveGlyphCache?
  ) async -> NSAdaptiveImageGlyph? {
    guard !Task.isCancelled else { return nil }
    guard let normalizedIdentifier = try? normalizedContentIdentifier(contentIdentifier) else {
      return nil
    }
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    let maximumPixelDimension = normalizedPixelDimension(maximumDimension)
    let normalizedQuality = normalizedCompressionQuality(compressionQuality)
    if let cache {
      let key = AdaptiveGlyphCache.Key(
        contentIdentifier: normalizedIdentifier,
        maximumPixelDimension: maximumPixelDimension,
        accessibilityDescription: normalizedDescription,
        compressionQuality: normalizedQuality,
        identifierPolicy: identifierPolicy)
      return await resolvedGlyph(
        imageData: imageData,
        encodedIdentifier: encodedIdentifier,
        normalizedDescription: normalizedDescription,
        maximumPixelDimension: maximumPixelDimension,
        normalizedQuality: normalizedQuality,
        key: key,
        cache: cache)?.glyph
    }
    let stageHandler = Self.onStage
    guard
      let content = try? await GlyphWorkerPool.shared.run({ cancellation in
        try encodeImageContent(
          imageData: imageData,
          contentIdentifier: encodedIdentifier,
          accessibilityDescription: normalizedDescription,
          maximumPixelDimension: maximumPixelDimension,
          compressionQuality: normalizedQuality,
          cancellation: cancellation,
          stageHandler: stageHandler)
      })
    else {
      return nil
    }
    return await makeSystemGlyphOnWorkerPool(imageContent: content)
  }

  /// Forge an adaptive image glyph from an already-decoded `CGImage`.
  ///
  /// This path performs no EXIF work, never upscales, and uses CoreGraphics
  /// resizing only when the source exceeds the selected bound. The longer-edge
  /// default is 512 pixels and hard-clamps at 1,024. Returns `nil` if encoding,
  /// preflight, or system acceptance fails. This synchronous source-image API
  /// is compile-time unavailable on watchOS.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeGlyph(
    cgImage: CGImage,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped
  ) -> NSAdaptiveImageGlyph? {
    guard
      let content = try? makeImageContent(
        cgImage: cgImage,
        contentIdentifier: contentIdentifier,
        accessibilityDescription: accessibilityDescription,
        maximumDimension: maximumDimension,
        compressionQuality: compressionQuality,
        identifierPolicy: identifierPolicy)
    else { return nil }
    return systemGlyph(imageContent: content)
  }

  /// Asynchronously forge an adaptive image glyph from an already-decoded
  /// `CGImage` off `@MainActor`.
  ///
  /// Resizing, HEIC encoding, validation, and glyph construction run on a
  /// bounded background worker queue with cancellation checkpoints. Returns
  /// `nil` if the task is cancelled or if encoding, preflight, or system
  /// acceptance fails. This source-image API is compile-time unavailable on
  /// watchOS.
  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  public static func makeGlyph(
    cgImage: CGImage,
    contentIdentifier: String,
    accessibilityDescription: String? = nil,
    maximumDimension: CGFloat = defaultMaximumDimension,
    compressionQuality: CGFloat = defaultCompressionQuality,
    identifierPolicy: IdentifierPolicy = .descriptionScoped,
    cache: AdaptiveGlyphCache?
  ) async -> NSAdaptiveImageGlyph? {
    guard !Task.isCancelled else { return nil }
    guard let normalizedIdentifier = try? normalizedContentIdentifier(contentIdentifier) else {
      return nil
    }
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    let encodedIdentifier = encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
    let maximumPixelDimension = normalizedPixelDimension(maximumDimension)
    let normalizedQuality = normalizedCompressionQuality(compressionQuality)
    if let cache {
      let key = AdaptiveGlyphCache.Key(
        contentIdentifier: normalizedIdentifier,
        maximumPixelDimension: maximumPixelDimension,
        accessibilityDescription: normalizedDescription,
        compressionQuality: normalizedQuality,
        identifierPolicy: identifierPolicy)
      return await resolvedGlyph(
        cgImage: cgImage,
        encodedIdentifier: encodedIdentifier,
        normalizedDescription: normalizedDescription,
        maximumPixelDimension: maximumPixelDimension,
        normalizedQuality: normalizedQuality,
        key: key,
        cache: cache)?.glyph
    }
    let stageHandler = Self.onStage
    guard
      let content = try? await GlyphWorkerPool.shared.run({ cancellation in
        try encodeImageContent(
          cgImage: cgImage,
          contentIdentifier: encodedIdentifier,
          accessibilityDescription: normalizedDescription,
          maximumPixelDimension: maximumPixelDimension,
          compressionQuality: normalizedQuality,
          cancellation: cancellation,
          stageHandler: stageHandler)
      })
    else {
      return nil
    }
    return await makeSystemGlyphOnWorkerPool(imageContent: content)
  }

  /// Build a glyph from bounded pre-forged adaptive-glyph content.
  ///
  /// This accepts externally forged data and reconstructs glyphs from cached
  /// bytes; neither origin bypasses preflight. Input must be nonempty and no
  /// larger than 1,048,576 bytes, have type
  /// `NSAdaptiveImageGlyph.contentType`, and contain one to eight
  /// representations. Every representation must have integral width and height
  /// from 1 through 1,024 pixels. Cumulative pixels must not exceed 1,048,576,
  /// using checked arithmetic.
  ///
  /// The 1 MiB bound is AdaptiveGlyphKit's intentional 0.1.0 policy, not a
  /// documented Apple limit. There is no caller-selectable unlimited sentinel.
  /// The `contentIdentifier` and `contentDescription` are read from the bytes.
  /// `NSAdaptiveImageGlyph` may reuse cached metadata (including
  /// `contentDescription`) for a `contentIdentifier` already constructed in
  /// the current process; use distinct `contentIdentifier` values when
  /// distinct accessibility descriptions are needed at runtime.
  /// Structural parsing and glyph parsing are synchronous; validate and cache
  /// reusable content outside rendering callbacks.
  public static func makeGlyph(imageContent: Data) -> NSAdaptiveImageGlyph? {
    guard AdaptiveImageGlyphContentValidator.accepts(imageContent) else { return nil }
    return systemGlyph(imageContent: imageContent)
  }

  /// Asynchronously validate and build a glyph from bounded pre-forged
  /// adaptive-glyph content off `@MainActor`.
  ///
  /// Structural validation and `NSAdaptiveImageGlyph` construction run on a
  /// bounded background worker queue with cancellation checkpoints. When
  /// `cache` is provided and the validated content carries a
  /// `contentIdentifier`, the validated bytes are stored in `cache` for
  /// subsequent lookups.
  ///
  /// This API is available on every supported platform, including watchOS.
  public static func makeGlyph(
    imageContent: Data,
    cache: AdaptiveGlyphCache?
  ) async -> NSAdaptiveImageGlyph? {
    guard !Task.isCancelled else { return nil }
    guard
      !imageContent.isEmpty,
      imageContent.count <= maximumImageContentByteCount
    else {
      return nil
    }
    let digest = cache != nil ? AdaptiveGlyphCache.digest(for: imageContent) : nil
    if let cache, let digest,
      let hit = await cache.validatedEntry(matching: imageContent, digest: digest)
    {
      if let cachedGlyph = hit.glyph {
        return cachedGlyph
      }
      guard let glyph = await makeSystemGlyphOnWorkerPool(imageContent: imageContent) else {
        return nil
      }
      await cache.attachGlyph(glyph, for: hit.key, matching: imageContent)
      return glyph
    }
    let stageHandler = Self.onStage
    guard
      let validation = try? await GlyphWorkerPool.shared.run({ cancellation in
        stageHandler?(.beforeValidation)
        try cancellation.checkCancellation()
        return AdaptiveImageGlyphContentValidator.validate(imageContent)
      }),
      validation.isValid
    else {
      return nil
    }
    guard let glyph = await makeSystemGlyphOnWorkerPool(imageContent: imageContent) else {
      return nil
    }
    if let cache, let contentIdentifier = validation.contentIdentifier {
      await cache.storeValidated(
        imageContent,
        digest: digest,
        glyph: glyph,
        for: AdaptiveGlyphCache.Key(
          contentIdentifier: contentIdentifier,
          accessibilityDescription: validation.accessibilityDescription))
    }
    return glyph
  }

  /// Transfers a freshly created immutable `NSAdaptiveImageGlyph` out of the
  /// worker closure without assuming SDK `Sendable` conformance.
  private struct GlyphTransferBox: @unchecked Sendable {
    let glyph: NSAdaptiveImageGlyph?
  }

  static func makeSystemGlyphOnWorkerPool(
    imageContent: Data
  ) async -> NSAdaptiveImageGlyph? {
    guard !Task.isCancelled else { return nil }
    let stageHandler = Self.onStage
    let boxed = try? await GlyphWorkerPool.shared.run { cancellation in
      stageHandler?(.beforeSystemGlyph)
      try cancellation.checkCancellation()
      return GlyphTransferBox(glyph: systemGlyph(imageContent: imageContent))
    }
    return boxed?.glyph
  }

  /// `NSAdaptiveImageGlyph(imageContent:)` is imported as non-failable but
  /// returns nil when the system rejects the content. Letting that null flow
  /// into a non-optional Swift class value is undefined behavior — under `-O`
  /// the optimizer removes the nil check and rejected content crashes with an
  /// NSException downstream. Calling alloc/init through the Objective-C
  /// runtime keeps the result optional end to end.
  static func systemGlyph(imageContent: Data) -> NSAdaptiveImageGlyph? {
    guard
      let allocated =
        NSAdaptiveImageGlyph
        .perform(NSSelectorFromString("alloc"))
    else { return nil }
    guard
      let initialized = allocated.takeUnretainedValue()
        .perform(NSSelectorFromString("initWithImageContent:"), with: imageContent as NSData)
    else {
      // init consumed the allocation and returned nil; nothing to balance.
      return nil
    }
    return initialized.takeRetainedValue() as? NSAdaptiveImageGlyph
  }

  // MARK: Encoding policy

  /// Returns the TIFF `DocumentName` identifier that `AdaptiveImageGlyphForge`
  /// encodes for the given `contentIdentifier`, `accessibilityDescription`, and
  /// `identifierPolicy`.
  ///
  /// Available on every supported platform, including watchOS, so consumers can
  /// predict or look up description-scoped identifiers consistently.
  ///
  /// - Throws: ``GlyphForgeError/invalidContentIdentifier`` when
  ///   `contentIdentifier` is empty or whitespace-only.
  public static func resolvedContentIdentifier(
    for contentIdentifier: String,
    accessibilityDescription: String? = nil,
    identifierPolicy: IdentifierPolicy = .descriptionScoped
  ) throws -> String {
    let normalizedIdentifier = try normalizedContentIdentifier(contentIdentifier)
    let normalizedDescription = normalizedAccessibilityDescription(accessibilityDescription)
    return encodedContentIdentifier(
      normalizedIdentifier: normalizedIdentifier,
      normalizedDescription: normalizedDescription,
      identifierPolicy: identifierPolicy)
  }

  static func encodedContentIdentifier(
    normalizedIdentifier: String,
    normalizedDescription: String?,
    identifierPolicy: IdentifierPolicy
  ) -> String {
    switch identifierPolicy {
    case .exact:
      return normalizedIdentifier
    case .descriptionScoped:
      guard let normalizedDescription else {
        return normalizedIdentifier
      }
      return "\(normalizedIdentifier)#desc=\(sha256Hex(normalizedDescription))"
    }
  }

  private static func sha256Hex(_ string: String) -> String {
    let digest = SHA256.hash(data: Data(string.utf8))
    let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
    for byte in digest {
      bytes.append(hexDigits[Int(byte >> 4)])
      bytes.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  static func normalizedContentIdentifier(_ contentIdentifier: String) throws -> String {
    let trimmed = contentIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw GlyphForgeError.invalidContentIdentifier
    }
    return trimmed
  }

  static func normalizedAccessibilityDescription(_ accessibilityDescription: String?) -> String? {
    guard
      let trimmed = accessibilityDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  static func normalizedPixelDimension(_ maximumDimension: CGFloat) -> Int {
    guard maximumDimension.isFinite else {
      return Int(maximumForgePixelDimension)
    }
    guard maximumDimension > 0 else {
      return Int(defaultMaximumDimension)
    }
    let clamped = min(max(maximumDimension, 1), maximumForgePixelDimension)
    return Int(clamped.rounded(.down))
  }

  static func normalizedCompressionQuality(_ compressionQuality: CGFloat) -> CGFloat {
    guard !compressionQuality.isNaN else {
      return defaultCompressionQuality
    }
    let clamped = min(max(compressionQuality, 0), 1)
    return clamped == 0 ? 0 : clamped
  }

  static func bitmapInfo(for alphaInfo: CGImageAlphaInfo) -> UInt32 {
    switch alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
      return CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    default:
      return CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    }
  }

  static func estimatedOutputCapacity(width: Int, height: Int) -> Int {
    let minimumCapacity = 16_384
    let maximumCapacity = maximumImageContentByteCount / 2
    guard width > 0, height > 0 else { return minimumCapacity }
    let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
    guard !overflow else { return maximumCapacity }
    return min(max(pixels / 2, minimumCapacity), maximumCapacity)
  }

  /// Holds an exclusively owned, no-longer-mutated `NSMutableData` alive for
  /// `Data`'s custom deallocator without triggering a copy.
  private struct RetainedMutableData: @unchecked Sendable {
    let storage: NSMutableData
  }

  static func transferFinalizedData(_ buffer: NSMutableData) -> Data {
    let byteCount = buffer.length
    guard byteCount > 0 else { return Data() }
    let retained = RetainedMutableData(storage: buffer)
    return Data(
      bytesNoCopy: buffer.mutableBytes,
      count: byteCount,
      deallocator: .custom { _, _ in
        withExtendedLifetime(retained) {}
      })
  }

  static func resizedImage(
    _ image: CGImage,
    maximumPixelDimension: Int
  ) -> CGImage? {
    guard maximumPixelDimension >= 1 else { return nil }
    let sourceMaximumDimension = max(image.width, image.height)
    guard sourceMaximumDimension > maximumPixelDimension else { return image }

    let scale = CGFloat(maximumPixelDimension) / CGFloat(sourceMaximumDimension)
    let width = max(1, Int((CGFloat(image.width) * scale).rounded(.down)))
    let height = max(1, Int((CGFloat(image.height) * scale).rounded(.down)))
    let preferredColorSpace: CGColorSpace?
    if let sourceColorSpace = image.colorSpace,
      sourceColorSpace.supportsOutput,
      sourceColorSpace.model == .rgb
    {
      preferredColorSpace = sourceColorSpace
    } else {
      preferredColorSpace = nil
    }

    let targetBitmapInfo = bitmapInfo(for: image.alphaInfo)
    let context: CGContext?
    if let preferredColorSpace,
      let preferredContext = makeResizeContext(
        width: width,
        height: height,
        colorSpace: preferredColorSpace,
        bitmapInfo: targetBitmapInfo)
    {
      context = preferredContext
    } else if let sRGB = CGColorSpace(name: CGColorSpace.sRGB) {
      context = makeResizeContext(
        width: width,
        height: height,
        colorSpace: sRGB,
        bitmapInfo: targetBitmapInfo)
    } else {
      context = nil
    }
    guard let context else {
      return nil
    }
    let bounds = CGRect(
      x: 0,
      y: 0,
      width: CGFloat(width),
      height: CGFloat(height))
    context.interpolationQuality = .high
    context.draw(image, in: bounds)
    return context.makeImage()
  }

  static func validatedEncodedOutput(_ output: Data) throws -> Data {
    guard AdaptiveImageGlyphContentValidator.accepts(output) else {
      throw GlyphForgeError.outputExceedsConsumerLimits
    }
    return output
  }

  // MARK: Source decode policy

  static let maximumSourceImageByteCount = 16 * 1_024 * 1_024
  static let maximumSourceImagePixelDimension = 8_192
  static let maximumSourceImagePixelCount = 33_554_432

  static let allowedSourceImageTypeIdentifiers: Set<String> = [
    UTType.png.identifier,
    UTType.jpeg.identifier,
    UTType.heic.identifier,
    UTType.heif.identifier,
    UTType.gif.identifier,
    UTType.webP.identifier,
    UTType.tiff.identifier,
    UTType.bmp.identifier,
    UTType.ico.identifier,
    UTType.icns.identifier,
  ]

  /// Validate source image byte count, raster container type, frame count, and
  /// frame-0 pixel bounds without caching before decoding.
  static func sourceImageSource(from imageData: Data) -> CGImageSource? {
    guard !imageData.isEmpty else { return nil }
    guard imageData.count <= maximumSourceImageByteCount else { return nil }

    let metadataOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(imageData as CFData, metadataOptions) else {
      return nil
    }
    guard
      let sourceType = CGImageSourceGetType(source),
      allowedSourceImageTypeIdentifiers.contains(sourceType as String)
    else {
      return nil
    }
    guard CGImageSourceGetCount(source) >= 1 else { return nil }
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(
        source, 0, metadataOptions) as? [CFString: Any],
      acceptsSourceImageProperties(properties)
    else {
      return nil
    }
    return source
  }

  static func acceptsSourceImageProperties(_ properties: [CFString: Any]) -> Bool {
    guard
      let dimensions = AdaptiveImageGlyphContentValidator.pixelDimensions(
        from: properties,
        maximumDimension: maximumSourceImagePixelDimension),
      let totalPixels = AdaptiveImageGlyphContentValidator.addingPixels(
        width: dimensions.width,
        height: dimensions.height,
        to: 0),
      totalPixels <= maximumSourceImagePixelCount
    else {
      return false
    }
    return true
  }

  // MARK: Private

  enum ForgeStage: Sendable {
    case beforeDecode
    case beforeResize
    case beforeEncode
    case beforeValidation
    case beforeSystemGlyph
    case beforeAttributedStringBridge
  }

  @TaskLocal
  static var onStage: (@Sendable (ForgeStage) -> Void)?

  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  static func resolvedGlyph(
    imageData: Data,
    encodedIdentifier: String,
    normalizedDescription: String?,
    maximumPixelDimension: Int,
    normalizedQuality: CGFloat,
    key: AdaptiveGlyphCache.Key,
    cache: AdaptiveGlyphCache
  ) async -> AdaptiveGlyphCache.GlyphEntryHit? {
    guard !Task.isCancelled else { return nil }
    if let cached = await cache.glyphEntry(for: key) {
      return cached
    }
    let stageHandler = Self.onStage
    guard
      let content = try? await cache.cachedOrProduce(
        for: key,
        validateResult: false,
        produce: {
          try await GlyphWorkerPool.shared.run { cancellation in
            try encodeImageContent(
              imageData: imageData,
              contentIdentifier: encodedIdentifier,
              accessibilityDescription: normalizedDescription,
              maximumPixelDimension: maximumPixelDimension,
              compressionQuality: normalizedQuality,
              cancellation: cancellation,
              stageHandler: stageHandler)
          }
        })
    else {
      return nil
    }
    guard let glyph = await makeSystemGlyphOnWorkerPool(imageContent: content) else {
      return nil
    }
    await cache.attachGlyph(glyph, for: key, matching: content)
    return AdaptiveGlyphCache.GlyphEntryHit(data: content, glyph: glyph)
  }

  @available(
    watchOS, unavailable,
    message: "Forge on an encoding-capable platform, then pass imageContent."
  )
  static func resolvedGlyph(
    cgImage: CGImage,
    encodedIdentifier: String,
    normalizedDescription: String?,
    maximumPixelDimension: Int,
    normalizedQuality: CGFloat,
    key: AdaptiveGlyphCache.Key,
    cache: AdaptiveGlyphCache
  ) async -> AdaptiveGlyphCache.GlyphEntryHit? {
    guard !Task.isCancelled else { return nil }
    if let cached = await cache.glyphEntry(for: key) {
      return cached
    }
    let stageHandler = Self.onStage
    guard
      let content = try? await cache.cachedOrProduce(
        for: key,
        validateResult: false,
        produce: {
          try await GlyphWorkerPool.shared.run { cancellation in
            try encodeImageContent(
              cgImage: cgImage,
              contentIdentifier: encodedIdentifier,
              accessibilityDescription: normalizedDescription,
              maximumPixelDimension: maximumPixelDimension,
              compressionQuality: normalizedQuality,
              cancellation: cancellation,
              stageHandler: stageHandler)
          }
        })
    else {
      return nil
    }
    guard let glyph = await makeSystemGlyphOnWorkerPool(imageContent: content) else {
      return nil
    }
    await cache.attachGlyph(glyph, for: key, matching: content)
    return AdaptiveGlyphCache.GlyphEntryHit(data: content, glyph: glyph)
  }

  private static func encodeImageContent(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String?,
    maximumPixelDimension: Int,
    compressionQuality: CGFloat,
    cancellation: GlyphWorkerPool.WorkerCancellation?,
    stageHandler: (@Sendable (ForgeStage) -> Void)?
  ) throws -> Data {
    if let cancellation {
      stageHandler?(.beforeDecode)
      try cancellation.checkCancellation()
    }
    guard
      let cgImage = normalizedImage(
        from: imageData,
        maximumPixelDimension: maximumPixelDimension)
    else {
      throw GlyphForgeError.cannotDecodeImage
    }
    return try encodeImageContent(
      cgImage: cgImage,
      contentIdentifier: contentIdentifier,
      accessibilityDescription: accessibilityDescription,
      maximumPixelDimension: maximumPixelDimension,
      compressionQuality: compressionQuality,
      cancellation: cancellation,
      stageHandler: stageHandler)
  }

  private static func encodeImageContent(
    cgImage: CGImage,
    contentIdentifier: String,
    accessibilityDescription: String?,
    maximumPixelDimension: Int,
    compressionQuality: CGFloat,
    cancellation: GlyphWorkerPool.WorkerCancellation?,
    stageHandler: (@Sendable (ForgeStage) -> Void)?
  ) throws -> Data {
    if let cancellation {
      stageHandler?(.beforeResize)
      try cancellation.checkCancellation()
    }
    guard
      let image = resizedImage(
        cgImage,
        maximumPixelDimension: maximumPixelDimension)
    else {
      throw GlyphForgeError.encodingFailed
    }
    if let cancellation {
      stageHandler?(.beforeEncode)
      try cancellation.checkCancellation()
    }
    let initialCapacity = estimatedOutputCapacity(width: image.width, height: image.height)
    guard let out = NSMutableData(capacity: initialCapacity) else {
      throw GlyphForgeError.encodingFailed
    }
    guard
      let dest = CGImageDestinationCreateWithData(
        out, UTType.heic.identifier as CFString, 1, nil)
    else {
      throw GlyphForgeError.encodingFailed
    }
    // TIFF DocumentName is the field NSAdaptiveImageGlyph reads as its
    // contentIdentifier and requires for acceptance; ImageDescription becomes
    // the contentDescription.
    var tiff: [CFString: Any] = [kCGImagePropertyTIFFDocumentName: contentIdentifier]
    if let accessibilityDescription {
      tiff[kCGImagePropertyTIFFImageDescription] = accessibilityDescription
    }
    let quality = normalizedCompressionQuality(compressionQuality)
    let properties: [CFString: Any] = [
      kCGImagePropertyTIFFDictionary: tiff,
      kCGImageDestinationLossyCompressionQuality: Double(quality),
    ]
    CGImageDestinationAddImage(dest, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw GlyphForgeError.encodingFailed }
    if let cancellation {
      stageHandler?(.beforeValidation)
      try cancellation.checkCancellation()
    }
    guard out.length <= maximumImageContentByteCount else {
      throw GlyphForgeError.outputExceedsConsumerLimits
    }
    return try validatedEncodedOutput(transferFinalizedData(out))
  }

  private static func makeResizeContext(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace,
    bitmapInfo: UInt32
  ) -> CGContext? {
    CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: colorSpace,
      bitmapInfo: bitmapInfo)
  }

  /// Decode `imageData`, apply EXIF orientation, and downsample so the longer
  /// edge is at most `maximumPixelDimension` (never upscaling).
  private static func normalizedImage(
    from imageData: Data,
    maximumPixelDimension: Int
  ) -> CGImage? {
    guard let source = sourceImageSource(from: imageData) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,  // bakes in EXIF orientation
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}
