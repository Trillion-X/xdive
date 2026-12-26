#!/bin/bash
# The Mac stage's own tests: the page's player over the desktop, in Apple's browser. FILTER takes some of them only.
set -u; O=$HOME/out; mkdir -p "$O/pictures"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
defaults write com.apple.universalaccess reduceMotion -bool false; . scripts/check-moments/xcode.sh; uname -m
bash scripts/check-moments/page-core.sh || exit 1
cd tools/play-moments/do-work/moment-stage-swift || exit 1
swift build --build-tests > "$O/build.txt" 2>&1; c=$?; echo "build: exit $c, $(since)"; grep -E 'error:' "$O/build.txt" | sort -u | cut -c1-400 | head -40; [ $c = 0 ] || exit 1
MOMENT_PICTURES=$O/pictures swift test --skip-build --filter "${FILTER:-.}" > "$O/tests.txt" 2>&1; c=$?
echo "tests: exit $c, $(since)"; grep -E 'error: -|Executed [0-9]+ tests|Fatal error|signal code' "$O/tests.txt" | sort -u | cut -c1-500 | head -60
exit $c
