import Foundation
import Testing

@testable import AdaptiveGlyphKit

#if !os(watchOS)
  @Suite("Forge output policy")
  struct ForgeOutputPolicyTests {
    @Test("512-pixel high-entropy content is consumable when returned", .requiresHEICEncoder)
    func highEntropy512() throws {
      let image = EncodingTestFixtures.deterministicNoiseImage(size: 512, seed: 0xA11CE)
      let content = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: image,
        contentIdentifier: "noise-512")
      #expect(content.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: content) != nil)
    }

    @Test("oversized encoded output reports the distinct error")
    func rejectsOversizedOutput() {
      let oversized = Data(
        repeating: 0,
        count: AdaptiveImageGlyphForge.maximumImageContentByteCount + 1)
      #expect(throws: GlyphForgeError.outputExceedsConsumerLimits) {
        try AdaptiveImageGlyphForge.validatedEncodedOutput(oversized)
      }
    }

    @Test("1,024-pixel high-entropy input never escapes the consumer policy", .requiresHEICEncoder)
    func highEntropy1024() throws {
      let image = EncodingTestFixtures.deterministicNoiseImage(size: 1_024, seed: 0xB10E)
      let content: Data
      do {
        content = try AdaptiveImageGlyphForge.makeImageContent(
          cgImage: image,
          contentIdentifier: "noise-1024",
          maximumDimension: AdaptiveImageGlyphForge.maximumForgePixelDimension)
      } catch {
        #expect(error as? GlyphForgeError == .outputExceedsConsumerLimits)
        return
      }
      #expect(try EncodingTestFixtures.maximumEdge(of: content) == 1_024)
      #expect(content.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
      #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: content) != nil)
    }

    @Test(
      "makeGlyph(cgImage:) enforces consumer limits via validatedEncodedOutput",
      .requiresHEICEncoder)
    func makeGlyphFromCGImageEnforcesConsumerLimits() throws {
      let image = EncodingTestFixtures.deterministicNoiseImage(size: 1_024, seed: 0xB10E)
      let id = "noise-1024-cg"
      let description = "1024 noise from CGImage"

      let encodedContent: Data?
      do {
        encodedContent = try AdaptiveImageGlyphForge.makeImageContent(
          cgImage: image,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: AdaptiveImageGlyphForge.maximumForgePixelDimension)
      } catch {
        #expect(error as? GlyphForgeError == .outputExceedsConsumerLimits)
        encodedContent = nil
      }

      let glyph = AdaptiveImageGlyphForge.makeGlyph(
        cgImage: image,
        contentIdentifier: id,
        accessibilityDescription: description,
        maximumDimension: AdaptiveImageGlyphForge.maximumForgePixelDimension)

      if let encodedContent {
        #expect(encodedContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
        let forged = try #require(glyph)
        let expectedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
          for: id,
          accessibilityDescription: description)
        #expect(forged.contentIdentifier == expectedID)
        #expect(forged.contentDescription == description)
        #expect(forged.imageContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
        #expect(AdaptiveImageGlyphContentValidator.accepts(forged.imageContent))
      } else {
        #expect(glyph == nil)
      }
    }

    @Test(
      "makeGlyph(imageData:) enforces consumer limits via validatedEncodedOutput",
      .requiresHEICEncoder)
    func makeGlyphFromImageDataEnforcesConsumerLimits() throws {
      let image = EncodingTestFixtures.deterministicNoiseImage(size: 1_024, seed: 0xB10E)
      let png = try EncodingTestFixtures.pngData(from: image)
      let id = "noise-1024-data"
      let description = "1024 noise from imageData"

      let encodedContent: Data?
      do {
        encodedContent = try AdaptiveImageGlyphForge.makeImageContent(
          imageData: png,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: AdaptiveImageGlyphForge.maximumForgePixelDimension)
      } catch {
        #expect(error as? GlyphForgeError == .outputExceedsConsumerLimits)
        encodedContent = nil
      }

      let glyph = AdaptiveImageGlyphForge.makeGlyph(
        imageData: png,
        contentIdentifier: id,
        accessibilityDescription: description,
        maximumDimension: AdaptiveImageGlyphForge.maximumForgePixelDimension)

      if let encodedContent {
        #expect(encodedContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
        let forged = try #require(glyph)
        let expectedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
          for: id,
          accessibilityDescription: description)
        #expect(forged.contentIdentifier == expectedID)
        #expect(forged.contentDescription == description)
        #expect(forged.imageContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount)
        #expect(AdaptiveImageGlyphContentValidator.accepts(forged.imageContent))
      } else {
        #expect(glyph == nil)
      }
    }

    @Test("makeGlyph(imageContent:) still rejects invalid external bytes")
    func makeGlyphFromImageContentRejectsInvalidExternalBytes() throws {
      let plainPNG = try EncodingTestFixtures.pngData(
        from: EncodingTestFixtures.solidImage(width: 64, height: 64))
      let oversized = Data(
        repeating: 0,
        count: AdaptiveImageGlyphForge.maximumImageContentByteCount + 1)
      let oversizedDimensionFixture = try GlyphFixture.data(
        named: "edge-1025",
        extension: "heic")

      for invalid in [
        Data(),
        Data([0x00, 0x01, 0x02, 0x03]),
        oversized,
        plainPNG,
        oversizedDimensionFixture,
      ] {
        #expect(AdaptiveImageGlyphContentValidator.accepts(invalid) == false)
        #expect(AdaptiveImageGlyphForge.makeGlyph(imageContent: invalid) == nil)
      }
    }
  }
#endif
