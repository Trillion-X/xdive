# The newest Xcode 26 of this Mac: its SDK is the one xDive is built with.
X=$(ls -d /Applications/Xcode_26*.app 2>/dev/null | sort -V | tail -1); [ -n "$X" ] && sudo xcode-select -s "$X"
echo "macOS $(sw_vers -productVersion), $(xcodebuild -version 2>/dev/null | head -1), $(swift --version 2>/dev/null | head -1 | cut -c1-60)"
