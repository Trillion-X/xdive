#!/usr/bin/env bash
# Build xdive.app and swap it into /Applications.
# Always signed with this Mac's own certificate (app/scripts/local-identity.sh), never ad hoc, so the
# Screen Recording, Accessibility and Microphone permissions stay after a rebuild.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLED="${1:-/Applications/xdive.app}"

XDIVE_SIGNING=stable "$ROOT/scripts/build_dmg.sh" --app

# Work on a copy and swap it in at the end: a step that fails must leave the installed app working.
APP="$(dirname "$INSTALLED")/.xdive-next.app"
trap 'chmod -R u+w "$APP" 2>/dev/null || true; rm -rf "$APP"' EXIT
chmod -R u+w "$APP" 2>/dev/null || true
rm -rf "$APP"
ditto "$ROOT/app/build/xdive.app" "$APP"
codesign --verify --deep --strict "$APP"
if ! codesign -dv --verbose=2 "$APP" 2>&1 | grep '^Authority='; then
  echo "FATAL: the app is signed ad hoc, so macOS would drop its permissions. Not installed." >&2
  exit 1
fi

echo "==> Stopping running xdive & xdive-service, then swapping in the new app..."
pkill -TERM -x xdive 2>/dev/null || true
# Only the service: the `xdive-service mcp` a chat holds open reconnects by itself, and stopping it cuts the chat off.
# OP-W5 one-release compatibility: stop the old serving process during the bundle swap too.
pkill -TERM -f "^$INSTALLED/Contents/MacOS/xdive-(service|daemon) serve([[:space:]]|$)" 2>/dev/null || true
sleep 1.2
if [ -d "$INSTALLED" ]; then
  OLD="$(mktemp -d)/xdive.app"
  mv "$INSTALLED" "$OLD"
  chmod -R u+w "$OLD"
  rm -rf "$(dirname "$OLD")"
fi
mv "$APP" "$INSTALLED"
trap - EXIT
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED" 2>/dev/null || true

open -g -a "$INSTALLED"
sleep 4
curl -sf http://127.0.0.1:8765/health && echo
