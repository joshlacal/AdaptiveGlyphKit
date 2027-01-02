# Changelog

## Unreleased

- Publish GitHub Releases from `CHANGELOG.md` notes in a tag-gated `publish-release` job in the release workflow.

## 0.2.1 - 2026-12-29

- Fix `.github/workflows/release.yml` `minimum-toolchain` watchOS 11.0 runtime setup on Xcode 16.0 (`16A242d`) by dropping the unsupported `-buildVersion` flag from `xcodebuild -downloadPlatform watchOS` and checking for an already-available runtime first.

## 0.2.0 - 2026-12-29

- Add `async` forging, consumption, and `AttributedString` glyph APIs backed by the bounded LRU actor `AdaptiveGlyphCache` with in-flight request deduplication and cancellation checkpoints.
- Enforce pre-decode source image header bounds, disable ImageIO source caching, normalize EXIF orientation during `Data` forging, and harden glyph color space, metadata, and dimension validation policies.
- Optimize `CGContext` pixel layout, buffer handling, HEIC compression quality, and direct `systemGlyph` routing after `makeImageContent`.
- Preserve Xcode 16.0 / Swift 6.0 strict concurrency compatibility across the test suite (`AsyncGlyphForgeTests`).
- Publish DocC documentation to GitHub Pages.
- Dual-license the package under MIT OR Apache-2.0 and refresh installation and source licensing documentation.
- Render bridged glyph test at the baseline 40 pt size.
- Adopt toolchain-native `swift format` linting, optional pre-commit hook, hardened clean-consumer and manifest verification, bundled-SDK parallel platform CI lanes with hung-host bounds, and read-only `CHANGELOG.md` release-notes validation.

## 0.1.0 - 2026-07-16

- Forge bounded adaptive image glyph content from Data and CGImage on iOS,
  macOS, Mac Catalyst, tvOS, and visionOS.
- Consume and render bounded pre-forged glyph content on watchOS 11.
- Fall back to readable attributed text when content is rejected.
- Construct glyphs through the Objective-C runtime so system-rejected content
  returns nil in Release builds instead of crashing.
