#!/usr/bin/env bash
# Build the voice that ships in the app and copy it to APP/Contents/MacOS/xdive-voice, unsigned.
# The local install and the release DMG both run it.
#   scripts/stage-voice.sh APP
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:?usage: stage-voice.sh APP}"
PKG="$ROOT/tools/voice-local-server/do-work/xdive-voice"
# The program holds the path of its build folder, so it is not built inside the home folder.
OUT="$(getconf DARWIN_USER_CACHE_DIR)xdive-voice-build"
swift build -c release --package-path "$PKG" --scratch-path "$OUT" --only-use-versions-from-resolved-file
rm -f "$APP/Contents/MacOS/xdive-voice"
cp "$OUT/release/xdive-voice" "$APP/Contents/MacOS/xdive-voice"
strip -Sx "$APP/Contents/MacOS/xdive-voice"
LICENCES="$APP/Contents/Resources/licences/FluidAudio"
rm -rf "$LICENCES"
mkdir -p "$LICENCES"
cp "$OUT/checkouts/FluidAudio/LICENSE" "$LICENCES/"
cp -R "$OUT/checkouts/FluidAudio/ThirdPartyLicenses" "$LICENCES/"
chmod -R u+w "$LICENCES"
"$APP/Contents/MacOS/xdive-voice" voices | grep -q '"record:voice:kokoro-af_heart"'
