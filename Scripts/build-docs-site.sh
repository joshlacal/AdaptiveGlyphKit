#!/usr/bin/env bash
# Builds the static DocC site for AdaptiveGlyphKit into _site/ (served at
# https://joshlacal.github.io/AdaptiveGlyphKit/). Mirrors the shared DocC CI workflow.
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")/.."

MODULE="AdaptiveGlyphKit"
BASE_PATH="AdaptiveGlyphKit"
SLUG=$(printf '%s' "$MODULE" | tr '[:upper:]' '[:lower:]')
BUILD_METHOD="${DOCC_BUILD_METHOD:-auto}"
DESTINATION="${XCODEBUILD_DESTINATION:-generic/platform=macOS}"

case "$BUILD_METHOD" in
  auto)
    xcode_major=$(xcodebuild -version | awk '/^Xcode / {split($2, v, "."); print v[1]}')
    [[ "$xcode_major" =~ ^[0-9]+$ ]] || { echo "error: could not determine Xcode major version" >&2; exit 1; }
    if (( xcode_major < 26 )); then
      BUILD_METHOD="xcodebuild"
    else
      BUILD_METHOD="swiftpm"
    fi
    ;;
  swiftpm|xcodebuild)
    ;;
  *)
    echo "error: unsupported DOCC_BUILD_METHOD '$BUILD_METHOD' (expected auto, swiftpm, or xcodebuild)" >&2
    exit 1
    ;;
esac

if [[ "$BUILD_METHOD" == "xcodebuild" ]]; then
  rm -rf _site .build/docs
  xcodebuild docbuild \
    -scheme "$MODULE" \
    -destination "$DESTINATION" \
    -derivedDataPath .build/docs \
    -quiet

  archive=$(find .build/docs -type d -name "$MODULE.doccarchive" -print -quit)
  test -n "$archive" || { echo "error: $MODULE.doccarchive not found under .build/docs" >&2; exit 1; }

  xcrun docc process-archive transform-for-static-hosting "$archive" \
    --output-path _site \
    --hosting-base-path "$BASE_PATH"
else
  rm -rf _site
  if [[ -d .build ]]; then
    find .build -type d -name symbolgraph -exec rm -rf {} +
  fi

  xcrun swift package dump-symbol-graph --minimum-access-level public

  # Swift Build uses .build/out, while the native builder uses a platform triple.
  graph=$(find .build -path "*/symbolgraph/$MODULE.symbols.json" -print -quit)
  test -s "$graph" || { echo "error: no public symbol graph for $MODULE" >&2; exit 1; }

  symbol_dir=$(mktemp -d "${TMPDIR:-/tmp}/docc-symbols.XXXXXX")
  trap 'rm -rf "$symbol_dir"' EXIT
  graph_dir="$(dirname "$graph")"
  cp "$graph" "$symbol_dir/"
  for ext in "$graph_dir/$MODULE@"*.symbols.json; do
    cp "$ext" "$symbol_dir/"
  done

  xcrun docc convert "Sources/$MODULE/$MODULE.docc" \
    --additional-symbol-graph-dir "$symbol_dir" \
    --transform-for-static-hosting \
    --hosting-base-path "$BASE_PATH" \
    --output-path _site
fi

cat > _site/index.html <<HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>$MODULE documentation</title>
<link rel="canonical" href="documentation/$SLUG/">
<meta http-equiv="refresh" content="0; url=documentation/$SLUG/">
</head>
<body><p><a href="documentation/$SLUG/">$MODULE documentation</a></p></body>
</html>
HTML
touch _site/.nojekyll

test -f "_site/documentation/$SLUG/index.html"
test -f "_site/data/documentation/$SLUG.json"
python3 - "_site/data/documentation/$SLUG.json" "$MODULE" <<'PY'
import json, sys

path, module_name = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as fh:
  data = json.load(fh)

root_url = (data.get("identifier") or {}).get("url")
refs = data.get("references") or {}
public_symbols = [
  url for url, ref in refs.items()
  if isinstance(ref, dict)
  and ref.get("kind") == "symbol"
  and url != root_url
  and ref.get("role") != "collection"
]
if not public_symbols:
  sys.stderr.write(f"error: no public symbols found in {path} for {module_name}\n")
  sys.exit(1)
print(f"Verified {len(public_symbols)} public symbol reference(s) in {path}")
PY
echo "Site ready in _site/documentation/$SLUG/"
