#!/bin/bash
# The player's tests that need no browser, one process for each file, side by side.
set -u; O=$HOME/out; mkdir -p "$O"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
bash scripts/check-moments/page-core.sh || exit 1; command -v ffmpeg > /dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq ffmpeg; } > "$O/ffmpeg.txt" 2>&1
echo "node $(node --version), $(ffmpeg -version | head -1 | cut -c1-40), $(since)"; cd tools/play-moments || exit 1
one() { node --test --test-skip-pattern='200 things in a page' "test/$1.test.mjs" > "$O/$1.txt" 2>&1; c=$?; echo "$c" > "$O/$1.code"; echo "$1: exit $c, $(grep -E '^(ℹ|#) (pass|fail)' "$O/$1.txt" | tr '\n' ' ') $(since)"; }
for f in stage shelf far on-a-server core sounds; do one $f & done; wait
grep -hE -A 14 '^ *✖|^not ok' "$O"/{stage,shelf,far,on-a-server,core,sounds}.txt | cut -c1-400 | head -150
cat "$O"/*.code | grep -qv '^0$' && exit 1; echo "all green, $(since)"
