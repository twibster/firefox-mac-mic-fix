#!/bin/bash
# Build the zip to upload to addons.mozilla.org: dist/mic-volume-fix-for-mac-<version>.zip
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(python3 -I -c 'import json; print(json.load(open("extension/manifest.json"))["version"])')"
OUT="dist/mic-volume-fix-for-mac-$VERSION.zip"
mkdir -p dist
rm -f "$OUT"
(cd extension && zip -q -r -X "../$OUT" . -x '.*')
unzip -l "$OUT"
echo "built $OUT"
