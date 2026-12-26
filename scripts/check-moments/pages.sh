#!/bin/bash
# The player in real browsers, on a Mac with a screen: the page tests, and films of the rows named in ROWS ("id id", or id?blanks={…}).
set -u; O=$HOME/out; mkdir -p "$O/films"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
bash scripts/check-moments/page-core.sh & core=$!
{ npm install --no-save --no-package-lock --ignore-scripts playwright@1.63.0 && npx playwright install chromium webkit; } > "$O/browsers.txt" 2>&1 & browsers=$!
command -v ffmpeg > /dev/null || HOMEBREW_NO_AUTO_UPDATE=1 brew install ffmpeg > "$O/ffmpeg.txt" 2>&1
wait $core || exit 1; wait $browsers || { tail -20 "$O/browsers.txt"; exit 1; }
echo "node $(node --version), $(ffmpeg -version | head -1 | cut -c1-40), $(sysctl -n machdep.cpu.brand_string), $(since)"; cd tools/play-moments || exit 1; code=0
if [ -z "${ROWS:-}" ]; then
  for f in page film core; do
    node --test "test/$f.test.mjs" > "$O/$f.txt" 2>&1; c=$?; [ $c = 0 ] || code=1
    echo "$f: exit $c, $(grep -E '^(ℹ|#) (pass|fail)' "$O/$f.txt" | tr '\n' ' ') $(since)"; grep -hE -A 14 '^ *✖|^not ok' "$O/$f.txt" | cut -c1-400 | head -60
  done
else
  for row in $ROWS; do
    id=${row%%\?*}; more=${row#"$id"}; more=${more#\?}
    node test/film.mjs "show/gallery.html?row=$id&seed=1&people=[\"Me\",\"Juno\",\"Theo\"]&$more" --ms "${MS:-6000}" --every 200 --sheet 15 --size 1440x900 --out "$O/films/$id" > "$O/films/$id.txt" 2>&1; echo "$id: exit $?, $(since)"; rm -rf "$O/films/$id/frames"
  done
fi
exit $code
