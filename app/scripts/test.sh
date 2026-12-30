#!/bin/sh
# Run the Swift test suite.
#
# With full Xcode, plain `swift test` works. With Command Line Tools only,
# SwiftPM cannot locate swift-testing's Testing.framework for the test runner
# it synthesises, so plain `swift test` builds but runs zero tests. Passing the
# framework path to every target fixes that. Newer Command Line Tools (Swift
# 6.3) also keep the framework's lib_TestingInterop.dylib in a separate lib
# folder, which needs its own rpath. Extra arguments go to swift test
# (for example: scripts/test.sh --filter ParserTests).
set -eu
# Never the real ai.freefall.app Keychain items: a suite that forgets to set
# KeychainStore.service still reads and writes a throwaway one.
export FREEFALL_KEYCHAIN_SERVICE="${FREEFALL_KEYCHAIN_SERVICE:-ai.freefall.tests}"
# Nor the xDive that runs on this Mac: its AIs would stand in the tests' lists, and a test could change its voice settings.
# Nothing answers at this address.
export XDIVE_SCREEN_LAYER_URL="${XDIVE_SCREEN_LAYER_URL:-http://127.0.0.1:9/}"
cd "$(dirname "$0")/.."

# macOS keeps an empty 42-byte file for every settings suite a test makes and removes.
# Delete the empty ones made since the first run in this checkout; the system writes some
# of them late, so the next run takes the last few.
stamp=.build/test-settings-since
mkdir -p .build
[ -f "$stamp" ] || touch "$stamp"
uuid='[0-9A-F]*-[0-9A-F]*-[0-9A-F]*-[0-9A-F]*-[0-9A-F]*'
clean_settings() {
  find "$HOME/Library/Preferences" -maxdepth 1 -type f -size 42c -newer "$stamp" \
    \( -name "ai.xdive.*$uuid.plist" -o -name "freefall.*$uuid.plist" \) -delete
}
trap clean_settings EXIT

# Left alone, Swift Testing starts every test at once. They stand in line for the one main thread, and on a Mac with few
# cores each of them waits so long that it gives up on what it waits for. Swift 6.3 and newer know this limit.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$((2 * $(sysctl -n hw.ncpu)))}"

# A run that stands still never writes its last lines, so its log can't say where. With STUCK_AFTER=900 (CI sets it: a good run takes up to 300), tests
# that take longer than that many seconds are ended, and the log shows what each of their threads was doing.
end_a_stuck_run() {
  waited=0
  while sleep 5 && kill -0 $$ 2>/dev/null; do
    tests=$(pgrep -P "$(pgrep -P $$ | paste -sd, -)" -f 'xctest|testing-helper' | head -1)   # only what this run started
    [ -n "$tests" ] || continue
    waited=$((waited + 5))
    [ "$waited" -ge "$STUCK_AFTER" ] || continue
    echo "The tests stand still. What each thread did after $waited seconds:"
    sample "$tests" 1 -mayDie -file /dev/stdout | sed -n '/^Call graph/,/^Total number/p' || true
    kill -9 "$tests"
    return
  done
}
if [ -n "${STUCK_AFTER:-}" ]; then end_a_stuck_run & fi

# Keep the offscreen drawing tests in a throwaway home.
export CFFIXED_USER_HOME="$PWD/.build/drawing-home"
mkdir -p "$CFFIXED_USER_HOME/Library/Preferences"
CLT_FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_LIB=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
run_tests() {
  if [ -d "$CLT_FW/Testing.framework" ] && ! xcrun --show-sdk-platform-path >/dev/null 2>&1; then
    swift test \
      -Xswiftc -F -Xswiftc "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_LIB" \
      "$@"
  else
    swift test "$@"
  fi
}
if [ -z "${RED_AGAIN:-}" ]; then
  run_tests "$@"
  exit
fi

# On a slow Mac a few tests that wait for something are red only beside all the others, each time different ones.
# With RED_AGAIN=1 (CI sets it) each red one runs again alone, and the run stays red only for what is red there too.
# The output goes through a named pipe: `run_tests | tee` would lose the exit code, and put swift where end_a_stuck_run doesn't look.
log=.build/full-run.log
pipe=.build/full-run.pipe
rm -f "$pipe"
mkfifo "$pipe"
tee "$log" < "$pipe" &
shown=$!
code=0
run_tests "$@" > "$pipe" 2>&1 || code=$?
# A program that a test left behind can hold the pipe open for good.
waited=0
while kill -0 "$shown" 2>/dev/null && [ "$waited" -lt 10 ]; do
  sleep 1
  waited=$((waited + 1))
done
kill "$shown" 2>/dev/null || true
rm -f "$pipe"
[ "$code" = 0 ] || python3 scripts/red_again.py "$log" "$code"
