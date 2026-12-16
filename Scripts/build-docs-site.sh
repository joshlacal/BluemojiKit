#!/usr/bin/env bash
# Builds the DocC site for BluemojiKit into ./_site, ready for GitHub Pages
# (https://joshlacal.github.io/BluemojiKit/). The same script runs in CI and locally.
set -euo pipefail
cd "$(dirname "$0")/.."

SCHEME="BluemojiKit"
MODULE="bluemojikit"
BASE_PATH="BluemojiKit"
export PETREL_LOCAL_INTEGRATION=0

# Build public symbols with SwiftPM, just as for a package consumer. Xcode's
# dependency warning overrides and interactive macro prompts break headless builds.
xcrun swift package dump-symbol-graph --minimum-access-level public
# Swift Build uses .build/out, while the native builder uses a platform triple.
graph=$(find .build -path "*/symbolgraph/$SCHEME.symbols.json" -print -quit)
test -s "$graph" || { echo "error: no public symbol graph for $SCHEME" >&2; exit 1; }

xcrun docc convert "Sources/$SCHEME/$SCHEME.docc" \
  --additional-symbol-graph-dir "$(dirname "$graph")" \
  --transform-for-static-hosting --hosting-base-path "$BASE_PATH" \
  --output-path _site

cat > _site/index.html <<HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>$SCHEME documentation</title>
<link rel="canonical" href="documentation/$MODULE/">
<meta http-equiv="refresh" content="0; url=documentation/$MODULE/">
</head>
<body><p><a href="documentation/$MODULE/">$SCHEME documentation</a></p></body>
</html>
HTML
touch _site/.nojekyll

test -f "_site/documentation/$MODULE/index.html"
test -f "_site/data/documentation/$MODULE.json"
echo "Site ready in _site/"
