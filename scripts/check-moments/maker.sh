#!/bin/bash
# The maker's own tests, and pictures of every state of it, light and dark. No window is ever shown. FILTER takes some of the tests only.
# What comes back: said.txt, build.txt, tests.txt, pictures/.
set -u; O=$HOME/out; mkdir -p "$O/pictures"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
. scripts/check-moments/xcode.sh; uname -m
# The tests look for the tables where the shared parts keep them. Here they are xDive's own.
mkdir -p tools/screen-look/read-data; cp -R app/Sources/XdiveClient/mac-look tools/screen-look/read-data/; cp app/Sources/XdiveClient/Resources/Tokens/screen-look-palette.json tools/screen-look/read-data/
cd tools/screen-look/do-work/screen-look-swift || exit 1
python3 - <<'P'
import re
text = open('Package.swift').read()
if 'MomentMakerTests' not in text:
    mark = '        .testTarget(\n            name: "ScreenLookMacChromeTests",'
    assert text.count(mark) == 1
    # The other tests of this package are not what is asked for here.
    start = text.index(mark)
    end = text.index('\n        ),\n', start) + len('\n        ),\n')
    text = text[:start] + '        .testTarget(name: "MomentMakerTests", dependencies: ["MomentMaker", "ScreenLookMacChrome"], swiftSettings: [.swiftLanguageMode(.v5)]),\n' + text[end:]
    open('Package.swift', 'w').write(text)
P
swift build --build-tests > "$O/build.txt" 2>&1; c=$?; echo "build: exit $c, $(since)"; grep -E 'error:|warning: (var|unused|imm)' "$O/build.txt" | sort -u | cut -c1-400 | head -60; [ $c = 0 ] || exit 1
# Drawing is mostly waiting for a picture to come to rest, so several draw at once. What is timed runs beside it in a process of its own.
if [ -z "${FILTER:-}" ]; then
  MOMENT_PICTURES=$O/pictures swift test --skip-build --filter MomentMakerPictures --parallel --num-workers 4 > "$O/drawn.txt" 2>&1; d=$?
  echo "pictures: exit $d, $(ls "$O/pictures" | grep -c png) of them, $(since)"; [ $d = 0 ] || grep -E 'error: -|Fatal error|signal code' "$O/drawn.txt" | sort -u | cut -c1-300 | head -30
else d=0; fi
swift test --skip-build --filter "${FILTER:-MomentMakerTests}" --skip MomentMakerPictures > "$O/tests.txt" 2>&1; c=$?
echo "tests: exit $c, $(since)"; grep -E 'error: -|Executed [0-9]+ tests|Fatal error|signal code' "$O/tests.txt" | sort -u | cut -c1-500 | head -80
[ $d = 0 ] && [ $c = 0 ]
