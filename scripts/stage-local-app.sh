#!/usr/bin/env bash
# Permanent, TCC-safe local staging & strict-signing script for /Applications/xdive.app.
# ALWAYS signs with the stable local certificate (`app/scripts/local-identity.sh` ->
# Freefall Local Signing in freefall-signing.keychain-db) and FAILS HARD instead of
# ever falling back to ad-hoc (`--sign -`), so macOS TCC Screen Recording, Accessibility,
# and Microphone grants NEVER reset on rebuild.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-/Applications/xdive.app}"
LOCAL_KC="$HOME/Library/Keychains/xdive-signing.keychain-db"
[ -f "$LOCAL_KC" ] || LOCAL_KC="$HOME/Library/Keychains/freefall-signing.keychain-db"

if [ ! -f "$LOCAL_KC" ]; then
  echo "FATAL: stable signing keychain not found at $LOCAL_KC — refusing ad-hoc fallback (which resets macOS TCC grants)." >&2
  exit 1
fi

OLD_KCS="$(security list-keychains -d user | sed 's/^[[:space:]]*"//;s/"[[:space:]]*$//')"
restore_kcs() {
  # shellcheck disable=SC2086
  security list-keychains -d user -s $OLD_KCS 2>/dev/null || true
}
trap restore_kcs EXIT

SIGN_ID="$(cd "$ROOT/app" && bash scripts/local-identity.sh)"
if [ -z "$SIGN_ID" ] || [ "$SIGN_ID" = "-" ]; then
  echo "FATAL: local-identity.sh returned empty/ad-hoc identity — refusing to wipe TCC grants." >&2
  exit 1
fi

# shellcheck disable=SC2086
security list-keychains -d user -s $OLD_KCS "$LOCAL_KC"

echo "==> Building release Swift app..."
swift build -c release --package-path "$ROOT/app"

echo "==> Building release CoreML ANE Parakeet dylib..."
ANE_PKG="$ROOT/tools/talk-to-my-ais-by-voice/do-work/coreml-ane"
swift build -c release --package-path "$ANE_PKG" --product xdive_parakeet_ane

echo "==> Stopping running xdive & xdive-daemon..."
pkill -TERM -x xdive 2>/dev/null || true
pkill -TERM -x xdive-daemon 2>/dev/null || true
sleep 1.2

echo "==> Staging Swift binary, resources, Rust daemon & 9 native dylibs into $APP..."
chmod -R u+w "$APP/Contents/Resources/brain/tools" "$APP/Contents/Resources/brain/python" "$APP/Contents/Resources/brain/src" 2>/dev/null || true
rm -rf "$APP/Contents/Resources/brain/python" "$APP/Contents/Resources/brain/src"
cp -f "$ROOT/app/.build/release/XdiveApp" "$APP/Contents/MacOS/xdive"
cp -f "$ROOT/crates/xdive-daemon/target/release/xdive-daemon" "$APP/Contents/MacOS/xdive-daemon"
if [ -f "$ROOT/app/Resources/AppIcon.icns" ]; then
  cp -f "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
rm -rf "$APP/Contents/Resources/xdive_XdiveClient.bundle"
cp -R "$ROOT/app/.build/release/xdive_XdiveClient.bundle" "$APP/Contents/Resources/xdive_XdiveClient.bundle"
if [ -d "$ROOT/app/.build/release/xdive_XdiveApp.bundle" ]; then
  rm -rf "$APP/Contents/Resources/xdive_XdiveApp.bundle"
  cp -R "$ROOT/app/.build/release/xdive_XdiveApp.bundle" "$APP/Contents/Resources/xdive_XdiveApp.bundle"
fi
mkdir -p "$APP/Contents/Resources/brain/tools/screens/show/built" \
         "$APP/Contents/Resources/brain/tools/screens/read-data/screen-flows" \
         "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/models" \
         "$APP/Contents/Resources/brain/tools/share-cursors-between-people-and-computers/read-data" \
         "$APP/Contents/Resources/brain/tools/operate-a-computer-screen/read-data" \
         "$APP/Contents/Resources/brain/tools/let-an-ai-write-a-guided-tour-for-the-moment/read-data" \
         "$APP/Contents/Resources/brain/tools/place-stickers-and-gifs-on-a-layer/read-data" \
         "$APP/Contents/Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data" \
         "$APP/Contents/Resources/brain/tools/route-model-calls/read-data" \
         "$APP/Contents/Resources/brain/tools/coordinate-tools-and-turns/read-data"
cp -f "$ROOT/tools/screens/what-this-tool-does-and-how-to-run-it.json" "$APP/Contents/Resources/brain/tools/screens/"
cp -f "$ROOT/tools/screens/read-data/provider-icons.json" "$APP/Contents/Resources/brain/tools/screens/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/screens/read-data/device-mirrors-and-sync.json" "$APP/Contents/Resources/brain/tools/screens/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/screens/read-data/screen-flows/"*.json "$APP/Contents/Resources/brain/tools/screens/read-data/screen-flows/"
cp -f "$ROOT/tools/screens/show/"*.mjs "$APP/Contents/Resources/brain/tools/screens/show/"
cp -f "$ROOT/tools/screens/show/"*.ts "$APP/Contents/Resources/brain/tools/screens/show/" 2>/dev/null || true
cp -f "$ROOT/tools/screens/show/built/coordinator-desk."{html,js,css} "$APP/Contents/Resources/brain/tools/screens/show/built/"
cp -f "$ROOT/tools/screens/show/built/screen-layer-host."{html,js,css} "$APP/Contents/Resources/brain/tools/screens/show/built/"
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/turn-routing.json" "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/"
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/voice-engines.json" "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/"
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/tts-engines.json" "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/"
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/standing-rule-triggers.json" "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/transport-adapters.json" "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/"
cp -f "$ROOT/tools/talk-to-my-ais-by-voice/read-data/models/"* "$APP/Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/models/"
cp -f "$ROOT/tools/route-model-calls/read-data/action-execution-ladder.json" "$APP/Contents/Resources/brain/tools/route-model-calls/read-data/"
cp -f "$ROOT/tools/route-model-calls/read-data/target-resolver-policy.json" "$APP/Contents/Resources/brain/tools/route-model-calls/read-data/"
cp -f "$ROOT/tools/route-model-calls/read-data/check-verifier-policy.json" "$APP/Contents/Resources/brain/tools/route-model-calls/read-data/"
cp -f "$ROOT/tools/route-model-calls/read-data/multimodal-endpoints.json" "$APP/Contents/Resources/brain/tools/route-model-calls/read-data/"
cp -f "$ROOT/tools/route-model-calls/read-data/byo-providers.json" "$APP/Contents/Resources/brain/tools/route-model-calls/read-data/"
cp -f "$ROOT/tools/coordinate-tools-and-turns/read-data/daemon-tools.json" "$APP/Contents/Resources/brain/tools/coordinate-tools-and-turns/read-data/"
cp -f "$ROOT/tools/share-cursors-between-people-and-computers/read-data/default-gestures.json" "$APP/Contents/Resources/brain/tools/share-cursors-between-people-and-computers/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/operate-a-computer-screen/read-data/escalation-policy.json" "$APP/Contents/Resources/brain/tools/operate-a-computer-screen/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/let-an-ai-write-a-guided-tour-for-the-moment/read-data/tutor-preset.json" "$APP/Contents/Resources/brain/tools/let-an-ai-write-a-guided-tour-for-the-moment/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json" "$APP/Contents/Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data/" 2>/dev/null || true
cp -f "$ROOT/tools/tell-our-own-voice-from-what-was-heard/read-data/heard-echo.mjs" "$APP/Contents/Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data/" 2>/dev/null || true
rm -rf "$APP/Contents/Resources/brain/tools/place-stickers-and-gifs-on-a-layer/read-data"
cp -R "$ROOT/tools/place-stickers-and-gifs-on-a-layer/read-data" "$APP/Contents/Resources/brain/tools/place-stickers-and-gifs-on-a-layer/read-data"
python3 "$ROOT/scripts/dmg_brain.py" stage-native --app "$APP"
ANE_DYLIB="$ANE_PKG/.build/release/libxdive_parakeet_ane.dylib"
if [ ! -f "$ANE_DYLIB" ]; then
  echo "FATAL: missing built CoreML ANE dylib at $ANE_DYLIB" >&2
  exit 1
fi
mkdir -p "$APP/Contents/Frameworks"
cp -f "$ANE_DYLIB" "$APP/Contents/Frameworks/libxdive_parakeet_ane.dylib"
chmod u+w "$APP/Contents/Frameworks/libxdive_parakeet_ane.dylib"
install_name_tool -id "@rpath/libxdive_parakeet_ane.dylib" "$APP/Contents/Frameworks/libxdive_parakeet_ane.dylib"
rm -rf "$APP/Contents/Resources/brain/python" "$APP/Contents/Resources/brain/src"
find "$APP" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
find "$APP" -name "*.pyc" -delete 2>/dev/null || true

cam_desc="$(/usr/libexec/PlistBuddy -c "Print :NSCameraUsageDescription" "$ROOT/app/Resources/xdive-Info.plist" 2>/dev/null || true)"
if [ -n "$cam_desc" ]; then
  /usr/libexec/PlistBuddy -c "Delete :NSCameraUsageDescription" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :NSCameraUsageDescription string $cam_desc" "$APP/Contents/Info.plist"
fi
git_sha="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || true)"
build_date="$(date -u +%Y-%m-%d)"
if [ -n "$git_sha" ]; then
  /usr/libexec/PlistBuddy -c "Delete :XdiveGitSHA" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :XdiveGitSHA string $git_sha" "$APP/Contents/Info.plist"
fi
if [ -n "$build_date" ]; then
  /usr/libexec/PlistBuddy -c "Delete :XdiveBuildDate" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :XdiveBuildDate string $build_date" "$APP/Contents/Info.plist"
fi

echo "==> Strict-signing with stable identity $SIGN_ID ($LOCAL_KC)..."
BRAIN_ENT="$ROOT/build/dmg/Brain-adhoc.entitlements"
for dylib in "$APP/Contents/Frameworks/"*.dylib; do
  codesign --keychain "$LOCAL_KC" --force --options runtime --timestamp=none --sign "$SIGN_ID" "$dylib"
done
codesign --keychain "$LOCAL_KC" --force --options runtime --timestamp=none --sign "$SIGN_ID" --entitlements "$BRAIN_ENT" "$APP/Contents/MacOS/xdive-daemon"
codesign --keychain "$LOCAL_KC" --force --options runtime --timestamp=none --sign "$SIGN_ID" --entitlements "$ROOT/app/Resources/xdive.entitlements" "$APP"

codesign --verify --deep --strict "$APP"
AUTH="$(codesign -dv --verbose=2 "$APP" 2>&1 | grep '^Authority=' | head -1 || true)"
echo "SIGNED_OK: $AUTH"
if [ -z "$AUTH" ]; then
  echo "FATAL: signature has no Authority (ad-hoc!) — refusing to launch." >&2
  exit 1
fi

chmod -R a-w "$APP/Contents/Resources/brain/tools" 2>/dev/null || true
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

open -g -a "$APP"
sleep 4
curl -sf http://127.0.0.1:8765/health && echo ""
curl -sfI http://127.0.0.1:8765/desk | head -3
codesign --verify --deep --strict "$APP" && echo "POST_LAUNCH_CODESIGN_STILL_STRICT_OK"
