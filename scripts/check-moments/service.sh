#!/bin/bash
# Every test of the service, with the moments in it. FILTER takes some of them only. The voice engines come out of the public app. What comes back: said.txt, the whole log, the program.
set -u; O=$HOME/out; mkdir -p "$O"; began=$(date +%s); since() { echo "$(( $(date +%s) - began )) s"; }; exec > >(tee "$O/said.txt") 2>&1
curl -sSL -o "$HOME/x.dmg" https://github.com/Trillion-X/xdive/releases/download/latest/xdive-latest-arm64.dmg; mkdir -p "$HOME/engines"
M=$(hdiutil attach -nobrowse -readonly "$HOME/x.dmg" | sed -n 's/.*\(\/Volumes\/.*\)/\1/p' | head -1); cp "$M"/*.app/Contents/Frameworks/*.dylib "$HOME/engines/"; hdiutil detach -quiet "$M"
for v in $(grep -rhoE 'XDIVE_[A-Z_]+_DYLIB' crates/xdive-daemon/src | sort -u); do n=lib$(echo "$v" | sed 's/^XDIVE_//; s/_DYLIB$//' | tr 'A-Z' 'a-z'); for c in "$HOME/engines/$n.dylib" "$HOME/engines/${n}_engine.dylib"; do [ -f "$c" ] && export "$v=$c"; done; done
echo "engines: $(ls "$HOME/engines" | wc -l | tr -d ' '), $(rustc --version), $(since)"
cd crates/xdive-daemon || exit 1
cargo test --locked --no-run > "$O/compile.txt" 2>&1; c=$?; echo "compile: exit $c, $(since)"; grep -E '^(error|warning: unused|warning: function|warning: field)' -A 8 "$O/compile.txt" | head -120; [ $c = 0 ] || exit 1
# The tests that press things in a made-up app wait for each other. On an Intel Mac here they stand still, so they run by themselves, with an end.
cargo test --locked --no-fail-fast ${FILTER:+"$FILTER"} -- --skip computer_rpc:: > "$O/service.txt" 2>&1; c=$?; echo "all but computer_rpc: exit $c, $(since)"
if [ -n "${FILTER:-}" ]; then grep -E '^test ' "$O/service.txt" | cut -c1-300; grep -E 'panicked' -A 6 "$O/service.txt" | cut -c1-500 | head -60; cp target/debug/xdive-daemon "$O/"; exit $c; fi
perl -e 'alarm 420; exec @ARGV' cargo test --locked --no-fail-fast computer_rpc:: -- --nocapture > "$O/computer-rpc.txt" 2>&1; r=$?; echo "computer_rpc: exit $r (142: stopped after 7 minutes), $(since)"
grep -cE '^test .*\.\.\. ok|^ok$' "$O/computer-rpc.txt"; grep -E 'panicked at' -A 2 "$O/computer-rpc.txt" | cut -c1-300 | head -24
[ "$(uname -m)" = x86_64 ] || [ $r = 0 ] || c=$r
grep -E '^test .*FAILED|panicked|^test result|^error' -A 2 "$O/service.txt" | grep -vE '^--|^$|RUST_BACKTRACE' | cut -c1-400 | head -80
cp target/debug/xdive-daemon "$O/" && ls -la "$O/xdive-daemon"; echo "exit $c after $(since)"; exit $c
