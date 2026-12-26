#!/bin/bash
# What the graphics layers of a real stage say of themselves on a real display, with pictures of the screen. What comes back: said.txt, run.txt, screen-*.jpg.
set -u; O=$HOME/out; mkdir -p "$O"; exec > >(tee "$O/said.txt") 2>&1
. scripts/check-moments/xcode.sh; . scripts/check-moments/game/as-the-person.sh; echo "$(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores"
D=tools/play-moments/do-work/moment-stage-swift; cp scripts/check-moments/game/PaintsProbe.swift "$D/Tests/MomentStageTests/"
swiftc -O scripts/check-moments/game/desk.swift -o "$HOME/desk" && gui "$HOME/desk" wide
bash scripts/check-moments/page-core.sh || exit 1
cd "$D" || exit 1; swift build --build-tests > "$O/build.txt" 2>&1; c=$?; echo "build: exit $c, $SECONDS s"; grep -E 'error:' "$O/build.txt" | sort -u | cut -c1-400 | head; [ $c = 0 ] || exit 1
gui env PATH="$PATH" HOME="$HOME" DEVELOPER_DIR="$(xcode-select -p)" swift test --skip-build --filter PaintsProbe > "$O/run.txt" 2>&1 & run=$!; from=$SECONDS
while kill -0 $run 2>/dev/null && [ $((SECONDS - from)) -lt 180 ]; do sleep 4; screencapture -x -t jpg "$O/screen-$((SECONDS - from)).jpg"; done
wait $run; c=$?; grep -E 'PAINTS|error|passed|failed' "$O/run.txt" | cut -c1-3000; exit $c
