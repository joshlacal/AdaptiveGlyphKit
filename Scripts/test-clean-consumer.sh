#!/bin/bash
set -euo pipefail

: "$ADAPTIVE_GLYPHKIT_URL"
: "$ADAPTIVE_GLYPHKIT_VERSION"

if [[ ! "$ADAPTIVE_GLYPHKIT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Version must be bare SemVer" >&2
  exit 1
fi
case "$ADAPTIVE_GLYPHKIT_URL" in
  https://*) ;;
  *) echo "URL must be public HTTPS" >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=Scripts/lib/toolchain.sh
source "$SCRIPT_DIR/lib/toolchain.sh"
toolchain_require_active_swift \
  --developer-dir-message "workflow must select and verify an exact Xcode first" \
  --require-swift-bin

ROOT="$(mktemp -d)"
trap 'status=$?; trap - EXIT; rm -rf "$ROOT"; exit "$status"' EXIT
mkdir -p "$ROOT/Sources/Consumer"

sed \
  -e "s|PACKAGE_URL|$ADAPTIVE_GLYPHKIT_URL|" \
  -e "s|PACKAGE_VERSION|$ADAPTIVE_GLYPHKIT_VERSION|" \
  > "$ROOT/Package.swift" <<'MANIFEST'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Consumer",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "PACKAGE_URL", exact: "PACKAGE_VERSION"),
  ],
  targets: [
    .executableTarget(
      name: "Consumer",
      dependencies: [
        .product(name: "AdaptiveGlyphKit", package: "AdaptiveGlyphKit")
      ]),
  ])
MANIFEST

cat > "$ROOT/Sources/Consumer/main.swift" <<'SOURCE'
import AdaptiveGlyphKit
import Foundation

let fallback = AttributedString.adaptiveImageGlyph(
  imageContent: Data(),
  fallback: ":glyph:")
precondition(String(fallback.characters) == ":glyph:")
_ = AdaptiveImageGlyphForge.makeGlyph(imageContent: Data())
SOURCE

"$SWIFT_BIN" package --package-path "$ROOT" resolve
"$SWIFT_BIN" build --package-path "$ROOT" -c release \
  -Xswiftc -strict-concurrency=complete \
  -Xswiftc -warnings-as-errors
