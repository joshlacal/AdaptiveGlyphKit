#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLEAN_CONSUMER_SCRIPT="$SCRIPT_DIR/test-clean-consumer.sh"

# shellcheck source=Scripts/test-clean-consumer.sh
source "$CLEAN_CONSUMER_SCRIPT"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/clean-consumer-manifest-test.XXXXXX")"
trap 'status=$?; trap - EXIT; rm -rf "$TMP_ROOT"; exit "$status"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_valid_manifest() {
  local url="$1"
  local version="$2"
  local actual="$TMP_ROOT/Package.swift"
  local expected="$TMP_ROOT/Expected.Package.swift"

  rm -f "$actual" "$expected"
  write_consumer_manifest "$url" "$version" "$actual"

  cat > "$expected" <<EXPECTED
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
EXPECTED

  diff -u "$expected" "$actual" || fail "generated manifest did not match expected output for $url @ $version"
}

assert_rejected() {
  local label="$1"
  local url="$2"
  local version="$3"
  local expected_err="$4"
  local manifest_path="$TMP_ROOT/rejected-Package.swift"
  local stderr_out=""

  rm -f "$manifest_path"
  if stderr_out="$(write_consumer_manifest "$url" "$version" "$manifest_path" 2>&1)"; then
    fail "expected write_consumer_manifest to reject $label"
  fi
  if [[ "$stderr_out" != *"$expected_err"* ]]; then
    fail "expected stderr containing '$expected_err' for $label, got: $stderr_out"
  fi
  if [[ -e "$manifest_path" ]]; then
    fail "manifest file should not be created when rejecting $label"
  fi

  if stderr_out="$(
    ADAPTIVE_GLYPHKIT_URL="$url" \
    ADAPTIVE_GLYPHKIT_VERSION="$version" \
    bash "$CLEAN_CONSUMER_SCRIPT" 2>&1
  )"; then
    fail "expected test-clean-consumer.sh to reject $label"
  fi
  if [[ "$stderr_out" != *"$expected_err"* ]]; then
    fail "expected script stderr containing '$expected_err' for $label, got: $stderr_out"
  fi
}

# Valid release URL and bare SemVer version.
assert_valid_manifest "https://github.com/joshlacal/AdaptiveGlyphKit.git" "1.2.3"

# Malformed URLs must be rejected.
assert_rejected "empty URL" "" "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL missing .git suffix" "https://github.com/joshlacal/AdaptiveGlyphKit" "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "non-HTTPS URL" "http://github.com/joshlacal/AdaptiveGlyphKit.git" "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "file URL" "file:///tmp/AdaptiveGlyphKit.git" "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with quote injection" 'https://github.com/joshlacal/AdaptiveGlyphKit.git"' "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with pipe delimiter" 'https://github.com/joshlacal/AdaptiveGlyphKit.git|evil' "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with command substitution" 'https://github.com/$(id)/AdaptiveGlyphKit.git' "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with backtick substitution" 'https://github.com/`id`/AdaptiveGlyphKit.git' "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with whitespace" "https://github.com/joshlacal/AdaptiveGlyphKit.git --flag" "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with embedded newline" $'https://github.com/joshlacal/AdaptiveGlyphKit.git\nhttps://evil.example/x.git' "1.2.3" "URL must be a public HTTPS .git URL"
assert_rejected "URL with trailing newline" $'https://github.com/joshlacal/AdaptiveGlyphKit.git\n' "1.2.3" "URL must be a public HTTPS .git URL"

# Malformed versions must be rejected.
assert_rejected "empty version" "https://github.com/joshlacal/AdaptiveGlyphKit.git" "" "Version must be bare SemVer"
assert_rejected "v-prefixed version" "https://github.com/joshlacal/AdaptiveGlyphKit.git" "v1.2.3" "Version must be bare SemVer"
assert_rejected "two-part version" "https://github.com/joshlacal/AdaptiveGlyphKit.git" "1.2" "Version must be bare SemVer"
assert_rejected "prerelease version" "https://github.com/joshlacal/AdaptiveGlyphKit.git" "1.2.3-rc.1" "Version must be bare SemVer"
assert_rejected "version with shell metacharacters" "https://github.com/joshlacal/AdaptiveGlyphKit.git" '1.2.3";id' "Version must be bare SemVer"
assert_rejected "version with embedded newline" "https://github.com/joshlacal/AdaptiveGlyphKit.git" $'1.2.3\n4.5.6' "Version must be bare SemVer"
assert_rejected "version with trailing newline" "https://github.com/joshlacal/AdaptiveGlyphKit.git" $'1.2.3\n' "Version must be bare SemVer"

echo "PASS: clean-consumer manifest substitution and input validation tests passed"
