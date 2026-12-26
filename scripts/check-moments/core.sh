#!/bin/bash
# Every test of the core, its parts side by side, and the core for pages. What comes back: said.txt, one log for each part, sentences.json, play_moments.wasm.
set -u; O=$HOME/out; mkdir -p "$O"; T=$PWD/tools/play-moments; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }
exec > >(tee "$O/said.txt") 2>&1
export RUSTUP_TOOLCHAIN=1.93.0; rustup toolchain install 1.93.0 --profile minimal -t wasm32-unknown-unknown > "$O/toolchain.txt" 2>&1 || { tail -5 "$O/toolchain.txt"; exit 1; }
cd "$T/do-work/rust" || exit 1; echo "tools ready after $(since)"; cargo fetch --locked > "$O/fetch.txt" 2>&1
export WRITE_SENTENCES=1 CARGO_PROFILE_TEST_OPT_LEVEL=1
cargo test --locked --no-run --message-format=json-render-diagnostics > "$O/build.json" 2> "$O/compile.txt"; c=$?; echo "compile: exit $c, $(since)"
grep -E '^(error|warning)' -A 12 "$O/compile.txt" | head -200
[ $c = 0 ] || exit 1
python3 - "$O/build.json" > "$O/programs.txt" <<'P'
import json, sys
for line in open(sys.argv[1]):
    one = json.loads(line) if line.startswith("{") else {}
    if one.get("executable") and one.get("profile", {}).get("test"): print(one["target"]["name"], one["executable"])
P
rm -f "$O/build.json"
part() { "${@:2}" > "$O/$1.txt" 2>&1; echo $? > "$O/$1.code"; }
while read -r name program; do part "$name" "$program" --test-threads 4 & done < "$O/programs.txt"
pages() {
  rm -f "$T/built-stored-bytes/play_moments.wasm"
  if node "$T/do-work/build.mjs" > "$O/pages.txt" 2>&1; then
    cp "$T/built-stored-bytes/play_moments.wasm" "$O/"; node --test --test-skip-pattern='200 things in a page' "$T/test/core.test.mjs" > "$O/both.txt" 2>&1; echo $? > "$O/pages.code"
  else echo 1 > "$O/pages.code"; fi
}
pages & wait
code=0; for one in "$O"/*.code; do said=$(cat "$one"); [ "$said" = 0 ] || code=1; echo "$(basename "$one" .code): exit $said"; done
for name in $(cut -d' ' -f1 "$O/programs.txt"); do echo "== $name"; grep -E 'FAILED|failed|test result|panicked|left:|right:' -A 1 "$O/$name.txt" | cut -c1-700 | head -80; done
grep -E '^(ℹ|#) (pass|fail)|^✖|^not ok' "$O/both.txt" | sort -u | head; [ -e "$O/both.txt" ] || tail -15 "$O/pages.txt"
cp "$T/test/sentences.json" "$O/"; cp "$T/built-stored-bytes/data.json" "$O/"; ls -la "$O/play_moments.wasm"; echo "done after $(since)"
exit $code
