#!/usr/bin/env bash
# Builds AdaptiveGlyphKit in Release for every supported platform against the
# SDKs bundled with the active Xcode (DEVELOPER_DIR).
#
# The simulator platforms compile through SwiftPM with an explicit SDK and a
# triple at the package's minimum deployment target. That needs only the SDK
# inside Xcode.app, not a downloaded simulator runtime: hosted runner images
# do not keep the runtimes that match an older Xcode's SDKs, and xcodebuild
# refuses every simulator destination (generic ones included) while the
# matching runtime is missing. Mac Catalyst has no simulator runtime and
# still builds through xcodebuild.

set -euo pipefail

: "${DEVELOPER_DIR:?run through the reviewed toolchain preflight}"
test -d "$DEVELOPER_DIR"
CANONICAL_DEVELOPER_DIR="$(cd "$DEVELOPER_DIR" && pwd -P)"
ACTIVE_SWIFT="$(/usr/bin/xcrun --find swift)"
CANONICAL_ACTIVE_SWIFT="$(cd "$(dirname "$ACTIVE_SWIFT")" && pwd -P)/$(basename "$ACTIVE_SWIFT")"
case "$CANONICAL_ACTIVE_SWIFT" in
  "$CANONICAL_DEVELOPER_DIR"/*) ;;
  *)
    echo "active Swift is outside DEVELOPER_DIR: $ACTIVE_SWIFT" >&2
    exit 1
    ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SCRATCH="$(mktemp -d "${RUNNER_TEMP:-/tmp}/adaptiveglyphkit-platform-sdks.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT

# sdk-name triple, one per simulator platform. The OS versions in the triples
# are the minimums declared in Package.swift.
platforms=(
  "iphonesimulator arm64-apple-ios18.0-simulator"
  "appletvsimulator arm64-apple-tvos18.0-simulator"
  "xrsimulator arm64-apple-xros2.0-simulator"
  "watchsimulator arm64-apple-watchos11.0-simulator"
)

for entry in "${platforms[@]}"; do
  sdk_name=${entry%% *}
  triple=${entry##* }
  sdk_path="$(/usr/bin/xcrun --sdk "$sdk_name" --show-sdk-path)"
  canonical_sdk_path="$(cd "$sdk_path" && pwd -P)"
  case "$canonical_sdk_path" in
    "$CANONICAL_DEVELOPER_DIR"/*) ;;
    *)
      echo "$sdk_name SDK is outside DEVELOPER_DIR: $sdk_path" >&2
      exit 1
      ;;
  esac
  sdk_version="$(/usr/bin/xcrun --sdk "$sdk_name" --show-sdk-version)"
  echo "Building Release for $triple against $sdk_name $sdk_version"
  /usr/bin/xcrun swift build \
    --configuration release \
    --triple "$triple" \
    --sdk "$sdk_path" \
    --scratch-path "$SCRATCH/$sdk_name" \
    -Xswiftc -strict-concurrency=complete \
    -Xswiftc -warnings-as-errors
done

echo "Building Release for Mac Catalyst"
/usr/bin/xcodebuild build -scheme AdaptiveGlyphKit -configuration Release \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath "$SCRATCH/catalyst" \
  SWIFT_STRICT_CONCURRENCY=complete SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
