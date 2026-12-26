#!/bin/bash
# Games in real browsers, one process for each file, side by side.
set -u; O=$HOME/out; mkdir -p "$O"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
bash scripts/check-moments/page-core.sh & core=$!
{ npm install --no-save --no-package-lock --ignore-scripts playwright@1.63.0 && npx playwright install chromium webkit; } > "$O/browsers.txt" 2>&1 & browsers=$!
wait $core || exit 1; wait $browsers || { tail -20 "$O/browsers.txt"; exit 1; }
echo "node $(node --version), $(sysctl -n machdep.cpu.brand_string), $(since)"; cd tools/play-moments || exit 1
one() { node --test "test/$1.test.mjs" > "$O/$1.txt" 2>&1; c=$?; echo "$c" > "$O/$1.code"; echo "$1: exit $c, $(grep -E '^(ℹ|#) (pass|fail)' "$O/$1.txt" | tr '\n' ' ') $(since)"; }
for f in friends-game game-page game-wrong; do one $f & done; wait
grep -hE -A 14 '^ *✖|^not ok' "$O"/*game*.txt | cut -c1-400 | head -120
cat "$O"/*.code | grep -qv '^0$' && exit 1; echo "all green, $(since)"
