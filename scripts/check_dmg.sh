#!/bin/sh
# Prove an xdive.dmg works on this Mac using the pure-Rust xdive-service layout:
# mount it read-only, verify xdive + xdive-service binaries, strict codesign,
# bundle metadata & entitlements, zero build/home path leaks, and run the
# app's own self-test from the mounted volume with a minimal PATH.
#
#   scripts/check_dmg.sh [path/to/xdive.dmg]              default: dist/xdive.dmg
#   scripts/check_dmg.sh --self-test [path/to/xdive.dmg]  also run live `xdive --self-test`
#
# Uses only tools every Mac has (hdiutil, codesign, plutil, grep). Without
# --self-test, nothing is launched with audio, microphone, or UI side effects.
# With --self-test, writes result.json and brain.log to a new
# run directory under build/dmg/check/ (XDIVE_CHECK_OUT to move it).
set -eu
# Resolved (pwd -P), as dmg_brain.py resolves the paths it builds from, so a
# checkout reached through a symlink is still found by the leak check below.
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
RUN_SELF_TEST=0
DMG=""
for arg in "$@"; do
  case "$arg" in
    --self-test) RUN_SELF_TEST=1 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *)
      [ -z "$DMG" ] || { printf 'FAIL: unexpected argument: %s\n' "$arg" >&2; exit 2; }
      DMG="$arg"
      ;;
  esac
done
DMG="${DMG:-$ROOT/dist/xdive.dmg}"
OUTPUT_ROOT="${XDIVE_CHECK_OUT:-$ROOT/build/dmg/check}"
MNT="$ROOT/build/dmg/mnt"
CLEAN_PATH=/bin:/sbin

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
[ -f "$DMG" ] || fail "no DMG at $DMG (run scripts/build_dmg.sh)"
mkdir -p "$OUTPUT_ROOT" "$MNT"
OUT=""
if [ "$RUN_SELF_TEST" = 1 ]; then
  OUT="$(mktemp -d "$OUTPUT_ROOT/run.XXXXXX")"
  echo "== self-test output: $OUT"
fi

echo "== mount $DMG (read-only)"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG"
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || hdiutil detach -quiet -force "$MNT" 2>/dev/null || true' EXIT INT TERM
APP="$MNT/xdive.app"
HELPER_APP="$MNT/Copy AI Setup Prompt.app"
PROMPT_TXT="$MNT/AI Setup Prompt.txt"
APP_BIN="$APP/Contents/MacOS/xdive"
SERVICE_BIN="$APP/Contents/MacOS/xdive-service"
[ -x "$APP_BIN" ] || fail "no xdive binary at $APP_BIN"
[ -x "$SERVICE_BIN" ] || fail "no bundled pure-Rust xdive-service at $SERVICE_BIN"
# OP-W5 one-release compatibility for MCP registrations made before the rename.
[ "$(readlink "${SERVICE_BIN%/*}/xdive-daemon")" = xdive-service ] || fail "missing MCP compatibility link"
[ ! -e "$APP/Contents/Resources/brain/python" ] || fail "retired Python bundle present at $APP/Contents/Resources/brain/python"
[ ! -e "$APP/Contents/Resources/brain/src" ] || fail "retired Python src present at $APP/Contents/Resources/brain/src"
codesign --verify --strict --deep "$APP" || fail "the app's signature does not verify"

echo "== tool data the app reads at runtime (stickers, voice and model lists, screens)"
WANT="$(mktemp -d)"
"$ROOT/scripts/stage-tool-data.sh" "$WANT"
DATA_DIFF="$(diff -rq "$WANT/Contents/Resources/brain/tools" "$APP/Contents/Resources/brain/tools" 2>&1 || true)"
rm -rf "$WANT"
[ -z "$DATA_DIFF" ] || fail "tool data differs from this checkout: $DATA_DIFF"
echo "   all present"

echo "== verify bundle metadata and camera entitlement"
PLIST="$APP/Contents/Info.plist"
CAM_DESC="$(plutil -extract NSCameraUsageDescription raw -o - "$PLIST" 2>/dev/null || echo "")"
GIT_SHA="$(plutil -extract XdiveGitSHA raw -o - "$PLIST" 2>/dev/null || echo "")"
[ -n "$CAM_DESC" ] || fail "missing NSCameraUsageDescription in Info.plist"
[ -n "$GIT_SHA" ] || fail "missing XdiveGitSHA in Info.plist"
ENTS_OUT="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
CAM_ENT="$(printf '%s' "$ENTS_OUT" | plutil -extract 'com\.apple\.security\.device\.camera' raw -o - - 2>/dev/null || echo "")"
[ "$CAM_ENT" = "true" ] || fail "missing com.apple.security.device.camera=true entitlement on xdive.app (got: '$CAM_ENT')"
echo "   XdiveGitSHA: $GIT_SHA"
echo "   NSCameraUsageDescription: $CAM_DESC"
echo "   com.apple.security.device.camera: $CAM_ENT"
if [ -f "$APP/Contents/Frameworks/libxdive_parakeet_ane.dylib" ]; then
  echo "   optional CoreML ANE dylib: present"
else
  echo "   optional CoreML ANE dylib: absent"
fi

echo "== the frameworks xdive needs are inside, with their licences"
# These are opened at runtime, so otool on the executable cannot find them.
team_of() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
SERVICE_TEAM="$(team_of "$SERVICE_BIN")"
[ -n "$SERVICE_TEAM" ] || fail "could not read the service signature"
for index in 0 1; do
  member="$(plutil -extract "$index.member" raw -o - "$ROOT/scripts/voice-runtime.lock.json")"
  lib="$APP/Contents/Frameworks/${member##*/}"
  [ -f "$lib" ] && [ ! -L "$lib" ] || fail "missing bundled voice library: $lib"
  codesign --verify --strict "$lib" || fail "invalid voice library signature: $lib"
  [ "$(team_of "$lib")" = "$SERVICE_TEAM" ] || fail "voice library and service have different signing teams: $lib"
done
cmp -s "$ROOT/app/licences/LiteRT.txt" "$APP/Contents/Resources/licences/LiteRT.txt" || fail "missing or incorrect voice runtime licence"
NEEDS="$(otool -L "$APP_BIN" | sed -n 's|^[[:space:]]*@rpath/\([^/ ]*\)\.framework/.*|\1|p')"
for fw in $NEEDS; do
  [ -f "$APP/Contents/Frameworks/$fw.framework/$fw" ] || fail "xdive needs $fw.framework, which is not in the app"
  ls "$APP/Contents/Resources/licences/$fw"/LICENSE* >/dev/null 2>&1 || fail "no licence for $fw in the app"
  otool -l "$APP_BIN" | grep -q '@executable_path/../Frameworks' || fail "xdive does not look in its own Frameworks"
done
for part in xdive moments rust onnxruntime; do
  [ "$part" != onnxruntime ] || [ -f "$APP/Contents/Frameworks/lib$part.dylib" ] || continue
  ls "$APP/Contents/Resources/licences/$part"/LICENSE* >/dev/null 2>&1 || fail "no licence for $part in the app"
done
echo "   ${NEEDS:-none needed}"

echo "== verify Tahoe-clean 2-step DMG contents (zero .command/.sh/.webloc)"
if find "$MNT" -maxdepth 2 \( -name '*.command' -o -name '*.sh' -o -name '*.webloc' \) | grep -q .; then
  fail "forbidden .command/.sh/.webloc file found in mounted DMG"
fi
[ -d "$HELPER_APP" ] || fail "missing Step 2 helper app: Copy AI Setup Prompt.app"
[ -f "$PROMPT_TXT" ] || fail "missing Step 2 fallback file: AI Setup Prompt.txt"
codesign --verify --strict --deep "$HELPER_APP" || fail "Copy AI Setup Prompt.app signature does not verify"
HELPER_PROMPT="$("$HELPER_APP/Contents/MacOS/CopySetupPromptApp" --print-prompt)"
[ -n "$HELPER_PROMPT" ] || fail "Copy AI Setup Prompt.app returned empty prompt"
grep -q -F "$HELPER_PROMPT" "$PROMPT_TXT" || fail "AI Setup Prompt.txt does not match Copy AI Setup Prompt.app prompt"
echo "   2-step DMG ok (Copy AI Setup Prompt.app + AI Setup Prompt.txt verified)"
echo "   signature ok: $(codesign -dv "$APP" 2>&1 | grep -E '^(Authority|Signature)=' | head -1)"
echo "   runtime flags: $(codesign -dv "$APP" 2>&1 | grep -o 'flags=[^ ]*' | head -1)"
if spctl --assess --type execute "$APP" 2>/dev/null; then
  echo "   Gatekeeper: accepted"
else
  echo "   Gatekeeper: not accepted (expected for an ad-hoc or un-notarized build)"
fi

echo "== no build or personal home paths inside the app"
[ -n "${HOME:-}" ] || fail "HOME is not set"
HOME_P="$(cd "$HOME" && pwd -P)"
LEAKS="$(grep -r -l -a -F -e "$ROOT" -e "$HOME" -e "$HOME_P" "$APP" "$HELPER_APP" 2>/dev/null | head -5 || true)"
[ -z "$LEAKS" ] || fail "build or home path inside the app (strip or rebuild): $LEAKS"
echo "   none (0 leaks in xdive.app and Copy AI Setup Prompt.app)"

echo "== no outside Python on the clean PATH ($CLEAN_PATH)"
if env -i PATH="$CLEAN_PATH" /bin/sh -c 'command -v python3 || command -v python || command -v uv' >/dev/null; then
  fail "a Python or uv is reachable on $CLEAN_PATH"
fi
echo "   none"

echo "== pure-Rust xdive-service --version (clean PATH, no audio/network/UI)"
SERVICE_VER="$(env -i HOME="$HOME" PATH="$CLEAN_PATH" "$SERVICE_BIN" --version)"
[ -n "$SERVICE_VER" ] || fail "xdive-service --version produced empty output"
env -i PATH="$CLEAN_PATH" "$APP/Contents/MacOS/xdive-voice" voices | grep -q record:voice:kokoro-af_heart ||
  fail "the app has no working voice at Contents/MacOS/xdive-voice"
echo "   $SERVICE_VER"

if [ "$RUN_SELF_TEST" = 1 ]; then
  echo "== xdive --self-test (only its own service before the yes > a session after it)"
  START=$(date +%s)
  env -i HOME="$HOME" USER="${USER:-}" LOGNAME="${LOGNAME:-}" PATH="$CLEAN_PATH" \
    "$APP_BIN" --self-test "$OUT" >"$OUT/self-test.out" 2>"$OUT/self-test.err" || true
  END=$(date +%s)
  [ -f "$OUT/result.json" ] || { cat "$OUT/self-test.err" >&2; fail "the self-test wrote no result"; }

  field() { plutil -extract "$1" raw -o - "$OUT/result.json" 2>/dev/null || echo ""; }
  OK="$(field ok)"
  GATE="$(field disclosure_gate_held)"
  SESSION="$(field session)"
  EXE="$(field brain_executable)"
  BUNDLED="$(field brain_bundled)"
  echo "   disclosure: before the yes only the service ran (no key, no session, no frame): $GATE"
  echo "   brain:      $EXE (bundled=$BUNDLED)"
  echo "   session:    $SESSION in $(field seconds) s (self-test total $((END - START)) s)"

  resolve() {
    d="$(dirname -- "$1")"
    if [ -d "$d" ]; then printf '%s/%s\n' "$(cd "$d" && pwd -P)" "$(basename -- "$1")"; else printf '%s\n' "$1"; fi
  }
  SERVICE_R="$(resolve "$SERVICE_BIN")"

  [ "$GATE" = "true" ] || fail "something connected before the disclosure was accepted"
  [ "$BUNDLED" = "true" ] && [ "$(resolve "$EXE")" = "$SERVICE_R" ] || fail "the app did not start its bundled xdive-service (got: $EXE)"
  [ "$OK" = "true" ] || fail "no session opened: $SESSION"
  echo "PASS ($OUT)"
else
  # Note: live `xdive --self-test` is opt-in (--self-test) because xdive-service initializes the audio/voice pipeline.
  echo "PASS ($DMG)"
fi
