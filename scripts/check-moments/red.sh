#!/bin/bash
# Each rule of a game with friends is broken once, and its own test has to go red. What comes back: said.txt.
set -u; O=$HOME/out; mkdir -p "$O"; exec > >(tee "$O/said.txt") 2>&1
export RUSTUP_TOOLCHAIN=1.93.0; rustup toolchain install 1.93.0 --profile minimal > "$O/toolchain.txt" 2>&1 || { tail -5 "$O/toolchain.txt"; exit 1; }
python3 scripts/check-moments/game/red.py "$PWD/tools/play-moments" 3; c=$?; echo "done after $SECONDS s"; exit $c
