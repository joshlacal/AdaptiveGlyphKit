#!/usr/bin/env bash
# Builds the static DocC site for AdaptiveGlyphKit into _site/ (served at
# https://joshlacal.github.io/AdaptiveGlyphKit/). Mirrors the shared DocC CI workflow.
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")/.."

MODULE="AdaptiveGlyphKit"
BASE_PATH="AdaptiveGlyphKit"
SLUG=$(printf '%s' "$MODULE" | tr '[:upper:]' '[:lower:]')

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
echo "Site ready in _site/documentation/$SLUG/"
