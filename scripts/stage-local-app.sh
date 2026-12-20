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

echo "==> Stopping running xdive & xdive-daemon..."
pkill -TERM -x xdive 2>/dev/null || true
pkill -TERM -x xdive-daemon 2>/dev/null || true
sleep 1.2

echo "==> Staging Swift binary, resources, Rust daemon & 4 native dylibs into $APP..."
chmod -R u+w "$APP/Contents/Resources/brain/tools" "$APP/Contents/Resources/brain/src" 2>/dev/null || true
cp -f "$ROOT/app/.build/release/XdiveApp" "$APP/Contents/MacOS/xdive"
cp -f "$ROOT/crates/xdive-daemon/target/release/xdive-daemon" "$APP/Contents/MacOS/xdive-daemon"
rm -rf "$APP/Contents/Resources/xdive_XdiveClient.bundle"
cp -R "$ROOT/app/.build/release/xdive_XdiveClient.bundle" "$APP/Contents/Resources/xdive_XdiveClient.bundle"
if [ -d "$ROOT/app/.build/release/xdive_XdiveApp.bundle" ]; then
  rm -rf "$APP/Contents/Resources/xdive_XdiveApp.bundle"
  cp -R "$ROOT/app/.build/release/xdive_XdiveApp.bundle" "$APP/Contents/Resources/xdive_XdiveApp.bundle"
fi
mkdir -p "$APP/Contents/Resources/brain/tools/screens/show/built"
cp -f "$ROOT/tools/screens/show/built/coordinator-desk."{html,js,css} "$APP/Contents/Resources/brain/tools/screens/show/built/"
cp -f "$ROOT/tools/screens/show/built/screen-layer-host."{html,js,css} "$APP/Contents/Resources/brain/tools/screens/show/built/"
python3 "$ROOT/scripts/dmg_brain.py" stage-native --app "$APP"

SITE_PKGS="$(find "$APP/Contents/Resources/brain/python" -maxdepth 3 -name "site-packages" -type d | head -1 || true)"
if [ -n "$SITE_PKGS" ]; then
  printf 'import sys\nsys.dont_write_bytecode = True\n' > "$SITE_PKGS/sitecustomize.py"
fi
find "$APP" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
find "$APP" -name "*.pyc" -delete 2>/dev/null || true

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

chmod -R a-w "$APP/Contents/Resources/brain/tools" "$APP/Contents/Resources/brain/src" 2>/dev/null || true

open -g -a "$APP"
sleep 4
curl -sf http://127.0.0.1:8765/health && echo ""
curl -sfI http://127.0.0.1:8765/desk | head -3
codesign --verify --deep --strict "$APP" && echo "POST_LAUNCH_CODESIGN_STILL_STRICT_OK"
