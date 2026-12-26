#!/bin/bash
# Every test of the service, with the moments in it. The voice engines come out of the public app. What comes back: said.txt, the whole log, the program.
set -u; O=$HOME/out; mkdir -p "$O"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
curl -sSL -o "$HOME/x.dmg" https://github.com/Trillion-X/xdive/releases/download/latest/xdive-latest-arm64.dmg; mkdir -p "$HOME/engines"
M=$(hdiutil attach -nobrowse -readonly "$HOME/x.dmg" | sed -n 's/.*\(\/Volumes\/.*\)/\1/p' | head -1); cp "$M"/*.app/Contents/Frameworks/*.dylib "$HOME/engines/"; hdiutil detach -quiet "$M"
for v in $(grep -rhoE 'XDIVE_[A-Z_]+_DYLIB' crates/xdive-daemon/src | sort -u); do n=lib$(echo "$v" | sed 's/^XDIVE_//; s/_DYLIB$//' | tr 'A-Z' 'a-z'); for c in "$HOME/engines/$n.dylib" "$HOME/engines/${n}_engine.dylib"; do [ -f "$c" ] && export "$v=$c"; done; done
echo "engines: $(ls "$HOME/engines" | wc -l | tr -d ' '), $(rustc --version), $(since)"
cd crates/xdive-daemon || exit 1
# The new test without the mend it is for: it has to fail.
git apply ../../scripts/living-list/was.patch && { cargo test --locked --lib a_running_share > "$O/without-the-mend.txt" 2>&1; echo "without the mend: exit $?, $(since)"; grep -E 'panicked|^test |^only|^  left|^ right' -A 2 "$O/without-the-mend.txt" | cut -c1-300 | head -12; git apply -R ../../scripts/living-list/was.patch; }
cargo test --locked --no-run > "$O/compile.txt" 2>&1; c=$?; echo "compile: exit $c, $(since)"; grep -E '^(error|warning: unused|warning: function|warning: field)' -A 8 "$O/compile.txt" | head -120; [ $c = 0 ] || exit 1
cargo test --locked --no-fail-fast > "$O/service.txt" 2>&1; c=$?
grep -E '^test .*FAILED|panicked|^test result|^error' -A 2 "$O/service.txt" | grep -vE '^--|^$|RUST_BACKTRACE' | cut -c1-400 | head -80
cp target/debug/xdive-daemon "$O/" && ls -la "$O/xdive-daemon"; echo "exit $c after $(since)"; exit $c
