#!/bin/bash
# On a GitHub Mac: the public download of xDive as its first start after the welcome, and the list of AIs tried on it with a real pointer.
#   run.sh APP | run.sh public
cd "$(dirname "$0")" || exit 1; O=$HOME/out; mkdir -p "$O"; U=$(id -u); exec > >(tee "$O/said.txt") 2>&1
gui() { sudo launchctl asuser "$U" sudo -u "$(id -un)" "$@"; }     # as the person who is logged in, in their session
swiftc -O living-list.swift -o "$HOME/living-list" || exit 1
if [ "$1" = public ]; then
  curl -sSL -o "$HOME/x.dmg" https://github.com/Trillion-X/xdive/releases/download/latest/xdive-latest-arm64.dmg
  M=$(hdiutil attach -nobrowse -readonly "$HOME/x.dmg" | sed -n 's/.*\(\/Volumes\/.*\)/\1/p' | head -1); cp -R "$M"/*.app /Applications/; hdiutil detach -quiet "$M"; A=/Applications/xdive.app
else A=$1; fi
B=$(/usr/libexec/PlistBuddy -c 'Print XdiveGitSHA' "$A/Contents/Info.plist"); echo "xDive ${B:0:7}, $(ls -la "$HOME/x.dmg" 2>/dev/null | awk '{print $5}') bytes, $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores"
# GitHub switches motion and glass off on its Macs. A person's Mac has them on, and with them xDive has more to draw.
for effect in reduceMotion reduceTransparency; do defaults write com.apple.universalaccess $effect -bool false; done
defaults write ai.xdive.app onboarded -bool true
gui "$A/Contents/MacOS/xdive" > "$O/xdive.log" 2>&1 &
sleep 12   # its first windows
gui "$HOME/living-list" "$A" "$O"; R=$?
echo "--- the end of xDive's own log"; tail -25 "$O/xdive.log" | cut -c1-300; ls -la "$HOME/.xdive" 2>/dev/null | head -30
exit $R
