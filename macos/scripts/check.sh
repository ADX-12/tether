#!/bin/bash
# Builds and runs both check groups side by side.
cd "$(dirname "$0")/.." || exit 1
swift build -c release --product tether-check 2>&1 | grep -E "error|Build of" 
out=$(mktemp -d); rc=0
.build/release/tether-check core > "$out/core" 2>&1 & a=$!
.build/release/tether-check large > "$out/large" 2>&1 & b=$!
if command -v node >/dev/null; then node scripts/quick-share-check.mjs .build/release/tether-check > "$out/quick" 2>&1; else echo "Quick Share checks skipped: Node.js is not installed" > "$out/quick"; fi & q=$!
wait $q || rc=1; wait $a || rc=1; wait $b || rc=1
echo "=== Quick Share"; cat "$out/quick"; echo "=== core"; cat "$out/core"; echo "=== large"; cat "$out/large"; rm -r "$out"; exit $rc
