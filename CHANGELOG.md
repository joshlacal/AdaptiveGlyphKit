# Changelog

## Unreleased

## 0.2.0 - 2026-12-29

- Publish DocC documentation to GitHub Pages.
- Dual-license the package under MIT OR Apache-2.0.
- Refresh installation and source licensing documentation.
- Render bridged glyph test at the baseline 40 pt size.
- Build supported platforms against bundled SDKs and bound hung test hosts in CI.
- Validate, preview, and publish GitHub Release notes from `CHANGELOG.md` in the release workflow.

## 0.1.0 - 2026-07-16

- Forge bounded adaptive image glyph content from Data and CGImage on iOS,
  macOS, Mac Catalyst, tvOS, and visionOS.
- Consume and render bounded pre-forged glyph content on watchOS 11.
- Fall back to readable attributed text when content is rejected.
- Construct glyphs through the Objective-C runtime so system-rejected content
  returns nil in Release builds instead of crashing.
