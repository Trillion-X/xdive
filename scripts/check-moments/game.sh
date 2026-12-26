#!/bin/bash
# Games between two people, played and filmed on a Mac that nobody uses: two services, two of the app's stages side by side, the room's real
# server between them, a real pointer. Then the same with the friend in a browser. What comes back: said.txt, films/, tests.txt, top.txt, crash reports.
# FILTER: the games, "sea-pong tug penalty-dock" if nothing is said.
set -u; O=$HOME/out; mkdir -p "$O/films" "$HOME/meet"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
. scripts/check-moments/xcode.sh; . scripts/check-moments/game/as-the-person.sh; X=$PWD
echo "$(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores"
swiftc -O scripts/check-moments/game/desk.swift -o "$HOME/desk" || exit 1; gui "$HOME/desk" wide
{ npm install --no-save --no-package-lock --ignore-scripts playwright@1.63.0 && npx playwright install chromium; } > "$O/browsers.txt" 2>&1 & browsers=$!
{ bash scripts/check-moments/page-core.sh && cd crates/xdive-daemon && cargo build --locked; } > "$O/daemon.txt" 2>&1 & daemon=$!
swift build --package-path app --build-tests > "$O/build.txt" 2>&1; c=$?; echo "app: exit $c, $(since)"; grep -E 'error:' "$O/build.txt" | sort -u | cut -c1-400 | head -40
wait $daemon; d=$?; echo "service: exit $d, $(since)"; [ $d = 0 ] || grep -E '^error' -A 8 "$O/daemon.txt" | head -60; wait $browsers; echo "browser: exit $?, $(since)"
[ $c = 0 ] && [ $d = 0 ] || exit 1
(cd "$X" && git ls-files -d | head -3); ls -la "$X/crates/xdive-daemon/target/debug/xdive-daemon"
top -l 0 -s 2 -n 12 -o cpu -stats pid,command,cpu,time,mem > "$O/top.txt" 2>&1 & top=$!
tests() { gui env PATH="$PATH" HOME="$HOME" DEVELOPER_DIR="$(xcode-select -p)" XDIVE_TEST_DAEMON="$X/crates/xdive-daemon/target/debug/xdive-daemon" XDIVE_GAME_HAND="$HOME/desk" XDIVE_GAME_FILMS="$O/films" XDIVE_GAMES="${FILTER:-sea-pong tug penalty-dock}" "$@"; }
# What still runs after SECONDS is looked at and ended: first what each thread of the tests does, then the film, so that it can be watched.
within() {
  local end=$((SECONDS + $1)) name=$2; shift 2; tests "$@" > "$O/$name.txt" 2>&1 & local run=$!
  while kill -0 $run 2>/dev/null && [ $SECONDS -lt $end ]; do sleep 10; screencapture -x -t jpg "$O/screen-$name-$SECONDS.jpg"; done
  if kill -0 $run 2>/dev/null; then
    echo "$name: ended after its time"; for p in $(pgrep -f 'swiftpm-testing-helper|xctest '); do sample "$p" 1 -mayDie -file "$O/$name-threads-$p.txt" > /dev/null 2>&1; done
    pkill -INT -f "$HOME/desk film"; sleep 3; pkill -9 -f 'swiftpm-testing-helper|xctest '; sleep 5
  fi
  pkill -INT -f "$HOME/desk film"; pkill -f 'xdive-daemon --socket'; pkill -f signal_server.mjs; wait $run || return
  # A program that ends in the middle of its test says "all good" too.
  grep -q 'Test run with 1 test.* passed' "$O/$name.txt" || { echo "$name: ended before its test did"; return 1; }
}
within 420 tests "$X/app/scripts/test.sh" --skip-build --filter 'aGameFromTheClickOnAFaceToItsEnd'; one=$?; echo "two apps: exit $one, $(since)"
(cd "$X/tools/play-moments" && gui env PATH="$PATH" HOME="$HOME" XDIVE_GAMES="${FILTER:-sea-pong tug penalty-dock}" node test/game-two-macs.mjs "$O/films" - "$HOME/meet") > "$O/browser.txt" 2>&1 & friend=$!
within 420 tests-browser XDIVE_GAME_TWO_MACS="$HOME/meet" "$X/app/scripts/test.sh" --skip-build --filter 'aGameWithAFriendInABrowserOnAnotherComputer'; two=$?; echo "app and browser: exit $two, $(since)"
pkill -f game-two-macs.mjs; wait $friend; three=$?; echo "the browser's end: exit $three"; kill $top
python3 "$X/scripts/check-moments/game/crashes.py" "$O"
grep -hE 'MEASURED|recorded an issue|failed after|passed after|Test run|error:|pressed |nothing called|no film' "$O/tests.txt" "$O/tests-browser.txt" | cut -c1-500 | head -80; tail -40 "$O/browser.txt" | cut -c1-400
ls -la "$O/films"; [ $one = 0 ] && [ $two = 0 ] && [ $three = 0 ]
