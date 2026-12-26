#!/bin/bash
# What a screen of GitHub's can do for a filmed game: its sizes, a film, a press.
set -u; O=$HOME/out; mkdir -p "$O"; exec > >(tee "$O/said.txt") 2>&1; . scripts/check-moments/xcode.sh; uname -m
. scripts/check-moments/game/as-the-person.sh
swiftc -O scripts/check-moments/game/desk.swift -o "$HOME/desk" || exit 1
gui "$HOME/desk" wide; gui "$HOME/desk" film "$O/try.mp4" & sleep 4
echo "Hello" > "$HOME/note.txt"; open -e "$HOME/note.txt"; sleep 4; gui "$HOME/desk" click com.apple.TextEdit AXTextArea; sleep 1
pkill -INT -x desk; sleep 2; screencapture -x "$O/end.png"; ls -la "$O"; [ -s "$O/try.mp4" ]
