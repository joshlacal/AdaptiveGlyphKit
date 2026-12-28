#if os(macOS)
  import AppKit
  import CoreGraphics
  import Testing
  @testable import AdaptiveGlyphKit

  @Suite("AppKit rendering")
  @MainActor
  struct AppKitRenderTests {

    private func sampleGlyph() throws -> NSAdaptiveImageGlyph {
      try TestImageSupport.sampleGlyph(
        contentIdentifier: "AC0FFEE0-0000-4AAA-8BBB-000011112222",
        accessibilityDescription: "sample")
    }

    /// Render an attributed string in an `NSTextView` (TextKit 2 + importsGraphics)
    /// offscreen and count chromatic pixels.
    private func renderPixels(_ attributed: NSAttributedString) -> Int {
      let frame = NSRect(x: 0, y: 0, width: 160, height: 60)
      let textView = NSTextView(frame: frame)
      textView.importsGraphics = true
      textView.backgroundColor = .white
      textView.font = .systemFont(ofSize: 40)
      textView.textStorage?.setAttributedString(attributed)

      // No NSWindow: cacheDisplay renders the view hierarchy without one, and
      // creating a window needs a window-server connection that hangs forever
      // in unbundled `swift test` processes on hosted CI runners.
      textView.layoutSubtreeIfNeeded()

      guard let rep = textView.bitmapImageRepForCachingDisplay(in: textView.bounds) else {
        return -1
      }
      textView.cacheDisplay(in: textView.bounds, to: rep)
      guard let cg = rep.cgImage else { return -1 }
      return TestImageSupport.chromaticPixelCount(in: cg)
    }

    @Test("NSTextView renders a forged glyph")
    func nsTextViewRenders() throws {
      let glyph = try sampleGlyph()
      let ns = NSMutableAttributedString(
        string: "\u{FFFC}",
        attributes: [.font: NSFont.systemFont(ofSize: 40)])
      ns.addAttribute(.adaptiveImageGlyph, value: glyph, range: NSRange(location: 0, length: 1))

      let blank = renderPixels(
        NSAttributedString(
          string: "\u{FFFC}",
          attributes: [.font: NSFont.systemFont(ofSize: 40)]))
      let withGlyph = renderPixels(ns)
      #expect(
        withGlyph > blank + 300,
        "expected the glyph to render in NSTextView (glyph=\(withGlyph) px, blank=\(blank) px)")
    }

    @Test("AttributedString(adaptiveImageGlyph:) round-trips through NSTextView on macOS")
    func bridgeRendersInNSTextView() throws {
      let glyph = try sampleGlyph()
      // Size the bridged glyph like the blank baseline (40 pt), so the comparison does not depend
      // on the default font size or on the display's backing scale (CI runners render at 1x).
      let bridged = NSMutableAttributedString(
        try #require(AttributedString(adaptiveImageGlyph: glyph)))
      bridged.addAttribute(
        .font, value: NSFont.systemFont(ofSize: 40),
        range: NSRange(location: 0, length: bridged.length))
      let blank = renderPixels(
        NSAttributedString(
          string: "\u{FFFC}",
          attributes: [.font: NSFont.systemFont(ofSize: 40)]))
      let withGlyph = renderPixels(bridged)
      #expect(
        withGlyph > blank + 300,
        "expected AttributedString(adaptiveImageGlyph:) to render on macOS (glyph=\(withGlyph) px, blank=\(blank) px)"
      )
    }
  }
#endif
