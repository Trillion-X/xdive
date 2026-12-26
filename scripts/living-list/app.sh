#!/bin/bash
# xDive's app: every test, then the red ones once more, alone. FILTER takes some of them only. Then the new tests on the old sources: there they have to fail.
set -u; O=$HOME/out; mkdir -p "$O/pictures" "$O/pictures-before"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
defaults write com.apple.universalaccess reduceMotion -bool false; sw_vers -productVersion; swift --version 2>/dev/null | head -1
. scripts/living-list/xcode.sh
swift build --package-path app --build-tests > "$O/build.txt" 2>&1; c=$?; echo "build: exit $c, $(since)"; grep -E 'error:' "$O/build.txt" | sort -u | cut -c1-400 | head -60; [ $c = 0 ] || exit 1
export STUCK_AFTER=600 XDIVE_WORLD_PICTURES=$O/pictures
# Intel Macs here have no graphics chip, and what draws with one ends its program: every suite in one of its own.
if [ "$(uname -m)" = x86_64 ]; then python3 scripts/living-list/suites.py "$O/suites" --only "${FILTER:-}"; c=$?; else
if [ -n "${FILTER:-}" ]; then app/scripts/test.sh --skip-build --filter "$FILTER" > "$O/tests.txt" 2>&1; else app/scripts/test.sh --skip-build > "$O/tests.txt" 2>&1; fi; c=$?
RED=$(grep -E ' Test [A-Za-z0-9_]+\(.*(recorded an issue|failed after)' "$O/tests.txt" | sed -E 's/.* Test ([A-Za-z0-9_]+)\(.*/\1/' | sort -u | paste -sd'|' -)
echo "tests: exit $c, $(since)"; grep -E 'recorded an issue|failed after|Test run|Executed [0-9]+ tests|error: -|MEASURED the list|MEASURED getting|Fatal error|signal code|stand still|failed assertion' "$O/tests.txt" | sort -u | cut -c1-400 | head -80
[ -z "${FILTER:-}" ] || grep -E '✔ Test .* passed after' "$O/tests.txt" | cut -c1-160
if [ $c != 0 ] && [ -n "$RED" ]; then echo "red beside the others: $RED"; app/scripts/test.sh --skip-build --no-parallel --filter "($RED)\\(" > "$O/alone.txt" 2>&1; a=$?; echo "alone: exit $a, $(since)"; grep -E 'recorded an issue|failed after|Test run' "$O/alone.txt" | sort -u | cut -c1-500 | head -40
  grep -q 'Test run with' "$O/tests.txt" && c=$a; fi
fi
# The new tests on the sources as they were.
if [ -s scripts/living-list/was-app.patch ] && git apply scripts/living-list/was-app.patch; then
  NEW=$(grep -v '^#' scripts/living-list/new-tests.txt | paste -sd'|' -); swift build --package-path app --build-tests > "$O/build-before.txt" 2>&1; b=$?; echo "as it was: build exit $b, $(since)"; grep -E 'error:' "$O/build-before.txt" | sort -u | cut -c1-300 | head -20
  if [ $b = 0 ]; then echo "as it was, the new tests, which have to fail:"; XDIVE_WORLD_PICTURES=$O/pictures-before app/scripts/test.sh --skip-build --no-parallel --filter "($NEW)\\(" > "$O/before.txt" 2>&1; echo "exit $?, $(since)"; grep -E '(✔|✘) Test [A-Za-z0-9_]+\(.*(passed|failed) after|Test run with|signal code|stand still' "$O/before.txt" | cut -c1-200 | sort -u; fi
fi
exit $c
