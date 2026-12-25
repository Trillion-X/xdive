#!/bin/bash
# On a GitHub Mac: starts an xdive.app as its first start after the welcome, and tries the card over an AI's cursor on it.
#   run.sh APP [button]     run.sh public     (the public download)
cd "$(dirname "$0")" || exit 1; mkdir -p "$HOME/out"; U=$(id -u)
gui() { sudo launchctl asuser "$U" sudo -u "$(id -un)" "$@"; }     # as the person who is logged in, in their session
if [ "$1" = public ]; then
  curl -sSL -o "$HOME/x.dmg" https://github.com/Trillion-X/xdive/releases/download/latest/xdive-latest-arm64.dmg
  M=$(hdiutil attach -nobrowse -readonly "$HOME/x.dmg" | sed -n 's/.*\(\/Volumes\/.*\)/\1/p' | head -1); cp -R "$M"/*.app /Applications/; hdiutil detach -quiet "$M"; A=/Applications/xdive.app
else A=$1; fi
B=$(/usr/libexec/PlistBuddy -c 'Print XdiveGitSHA' "$A/Contents/Info.plist"); echo "xDive ${B:0:7}, $(codesign -dv "$A" 2>&1 | grep -E '^(Authority|Signature|TeamIdentifier)' | head -1)"
swiftc -O real-card.swift -o "$HOME/real-card" || exit 1
# GitHub switches motion and glass off on its Macs. A person's Mac has them on, and with them xDive has more to draw.
for effect in reduceMotion reduceTransparency; do defaults write com.apple.universalaccess $effect -bool false; done
defaults write ai.xdive.app onboarded -bool true
gui "$A/Contents/MacOS/xdive" > "$HOME/out/xdive.log" 2>&1 &
python3 -c "import time; time.sleep(12)"   # its first windows
gui "$HOME/real-card" "$A" "$HOME/out" $2; R=$?
echo "--- the end of xDive's own log"; tail -25 "$HOME/out/xdive.log" | cut -c1-300; ls -la "$HOME/.xdive" 2>/dev/null | head -20
exit $R
