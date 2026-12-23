#!/usr/bin/env bash
# Permanent, TCC-safe local staging & strict-signing script for /Applications/xdive.app.
# ALWAYS signs with the stable local certificate (`app/scripts/local-identity.sh` ->
# "xdive Local Signing" in its own keychain) and FAILS HARD instead of
# ever falling back to ad-hoc (`--sign -`), so macOS TCC Screen Recording, Accessibility,
# and Microphone grants NEVER reset on rebuild.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-/Applications/xdive.app}"

. "$ROOT/app/scripts/local-identity.sh"
use_local_identity
SIGN_ID="$LOCAL_ID"

echo "==> Building release Swift app..."
swift build -c release --package-path "$ROOT/app"

echo "==> Building release CoreML ANE Parakeet dylib..."
ANE_PKG="$ROOT/tools/talk-to-my-ais-by-voice/do-work/coreml-ane"
swift build -c release --package-path "$ANE_PKG" --product xdive_parakeet_ane

# Work on a copy and swap it in at the end. Changing a library that a running service has open gets
# the tool doing it killed by macOS, and a step that fails must leave the installed app working.
INSTALLED="$APP"
APP="$(dirname "$INSTALLED")/.xdive-next.app"
rm -rf "$APP"
trap 'chmod -R u+w "$APP" 2>/dev/null || true; rm -rf "$APP"' EXIT
ditto "$INSTALLED" "$APP"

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
"$ROOT/scripts/stage-tool-data.sh" "$APP"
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
echo "==> The voice (xdive-voice)..."
"$ROOT/scripts/stage-voice.sh" "$APP"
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
for program in xdive-daemon xdive-voice; do
  codesign --keychain "$LOCAL_KC" --force --options runtime --timestamp=none --sign "$SIGN_ID" --entitlements "$BRAIN_ENT" "$APP/Contents/MacOS/$program"
done
codesign --keychain "$LOCAL_KC" --force --options runtime --timestamp=none --sign "$SIGN_ID" --entitlements "$ROOT/app/Resources/xdive.entitlements" "$APP"

codesign --verify --deep --strict "$APP"
AUTH="$(codesign -dv --verbose=2 "$APP" 2>&1 | grep '^Authority=' | head -1 || true)"
echo "SIGNED_OK: $AUTH"
if [ -z "$AUTH" ]; then
  echo "FATAL: signature has no Authority (ad-hoc!) — refusing to launch." >&2
  exit 1
fi

echo "==> Stopping running xdive & xdive-daemon, then swapping in the new app..."
pkill -TERM -x xdive 2>/dev/null || true
# Only the service: the `xdive-daemon mcp` a chat holds open reconnects by itself, and stopping it cuts the chat off.
pkill -TERM -f "^$INSTALLED/Contents/MacOS/xdive-daemon serve" 2>/dev/null || true
sleep 1.2
OLD="$(mktemp -d)/xdive.app"
mv "$INSTALLED" "$OLD"
mv "$APP" "$INSTALLED"
APP="$INSTALLED"
trap - EXIT
chmod -R u+w "$OLD"
rm -rf "$(dirname "$OLD")"

chmod -R a-w "$APP/Contents/Resources/brain/tools" 2>/dev/null || true
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

open -g -a "$APP"
sleep 4
curl -sf http://127.0.0.1:8765/health && echo ""
codesign --verify --deep --strict "$APP" && echo "POST_LAUNCH_CODESIGN_STILL_STRICT_OK"
