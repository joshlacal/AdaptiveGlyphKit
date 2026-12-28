#!/bin/bash
set -euo pipefail

validate_consumer_inputs() {
  local url="${1-}"
  local version="${2-}"

  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Version must be bare SemVer" >&2
    return 1
  fi
  if [[ ! "$url" =~ ^https://[A-Za-z0-9._/-]+\.git$ ]]; then
    echo "URL must be a public HTTPS .git URL" >&2
    return 1
  fi
}

write_consumer_manifest() {
  local url="${1-}"
  local version="${2-}"
  local destination="${3:?manifest destination path is required}"

  validate_consumer_inputs "$url" "$version" || return 1

  cat > "$destination" <<MANIFEST
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Consumer",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "${url}", exact: "${version}"),
  ],
  targets: [
    .executableTarget(
      name: "Consumer",
      dependencies: [
        .product(name: "AdaptiveGlyphKit", package: "AdaptiveGlyphKit")
      ]),
  ])
MANIFEST
}

# Compare canonical paths: runner images expose the same Xcode under alias
# symlinks, and xcrun reports the canonical one.
canonicalize() {
  printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"
}

main() {
  : "$ADAPTIVE_GLYPHKIT_URL"
  : "$ADAPTIVE_GLYPHKIT_VERSION"

  validate_consumer_inputs "$ADAPTIVE_GLYPHKIT_URL" "$ADAPTIVE_GLYPHKIT_VERSION"

  : "${DEVELOPER_DIR:?workflow must select and verify an exact Xcode first}"
  : "${SWIFT_BIN:?workflow must export the verified Xcode Swift binary first}"
  test -d "$DEVELOPER_DIR"
  EXPECTED_SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
  test "$(canonicalize "$SWIFT_BIN")" = "$(canonicalize "$EXPECTED_SWIFT")"
  test -x "$SWIFT_BIN"
  test "$(canonicalize "$(/usr/bin/xcrun --find swift)")" = "$(canonicalize "$SWIFT_BIN")"

  ROOT="$(mktemp -d)"
  trap 'status=$?; trap - EXIT; rm -rf "$ROOT"; exit "$status"' EXIT
  mkdir -p "$ROOT/Sources/Consumer"

  write_consumer_manifest "$ADAPTIVE_GLYPHKIT_URL" "$ADAPTIVE_GLYPHKIT_VERSION" "$ROOT/Package.swift"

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
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
  main "$@"
fi
