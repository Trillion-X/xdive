#!/bin/bash
# The Mac stage's tests again and again on one Mac, and what each thread did when the test program crashed. What comes back: said.txt, run-*.txt, *.ips.
set -u; O=$HOME/out; mkdir -p "$O/pictures"; exec > >(tee "$O/said.txt") 2>&1
defaults write com.apple.universalaccess reduceMotion -bool false; . scripts/check-moments/xcode.sh; uname -m
bash scripts/check-moments/page-core.sh || exit 1
cd tools/play-moments/do-work/moment-stage-swift || exit 1
swift build --build-tests > "$O/build.txt" 2>&1; c=$?; echo "build: exit $c, $SECONDS s"; grep -E 'error:' "$O/build.txt" | sort -u | cut -c1-400 | head; [ $c = 0 ] || exit 1
bad=0
run() {
  MOMENT_PICTURES=$O/pictures swift test --skip-build --filter "$2" > "$O/run-$1.txt" 2>&1; local c=$?; [ $c = 0 ] || bad=$((bad + 1))
  echo "run $1 ($2): exit $c, $SECONDS s, last: $(grep "^Test Case" "$O/run-$1.txt" | tail -1 | cut -c1-140)"; grep -hE 'error: -|signal code' "$O/run-$1.txt" | grep -oE 'error: -.*|unexpected signal.*' | cut -c1-300 | sort -u
}
for n in 1 2 3; do run "all-$n" .; done
for n in 1 2 3 4 5 6; do run "pictures-$n" 'testAPicture|testPictures'; done
python3 scripts/check-moments/game/crashes.py "$O"
echo "$bad of 9 runs were not green"; [ $bad = 0 ]
