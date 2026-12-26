#!/bin/bash
# The app built from this branch, then the same list test on it.
set -u; O=$HOME/out; mkdir -p "$O"; began=$(date +%s)
. scripts/living-list/xcode.sh
scripts/install.sh --debug > "$O/install.txt" 2>&1; c=$?; echo "install: exit $c after $(( $(date +%s) - began )) s"; [ $c = 0 ] || { grep -E 'error' "$O/install.txt" | sort -u | head -40; tail -20 "$O/install.txt"; exit 1; }
rm -rf /Applications/xdive.app; cp -R app/build/xdive.app /Applications/ || exit 1
exec bash scripts/living-list/run.sh /Applications/xdive.app
