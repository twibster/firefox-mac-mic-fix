#!/bin/bash
# Run the mic level test (~50 s). Talk at a steady, normal volume from the first chime to the last.
# Results are printed and saved to results-<timestamp>.txt next to this script.
set -euo pipefail
cd "$(dirname "$0")"
[ -d MicMatrix.app ] || ./build.sh
OUT="$(pwd)/results-$(date +%Y%m%d-%H%M%S).txt"
: > "$OUT"
echo "Mic test starting. If macOS asks, click Allow."
echo "From the first chime, count out loud at a normal speaking volume until the final chime (~50 s)."
tail -n +1 -f "$OUT" &
TAIL=$!
trap 'kill $TAIL 2>/dev/null || true' EXIT
open -W -n ./MicMatrix.app --args "$OUT"
sleep 0.5
echo "saved: $OUT"
