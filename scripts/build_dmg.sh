#!/bin/sh
# Build dist/xdive.dmg: macOS 26 Tahoe Gatekeeper-clean 2-step DMG containing:
#   Step 1: xdive.app -> Applications symlink
#   Step 2: signed, Hardened-Runtime, translocation-safe pure-Swift
#           "Copy AI Setup Prompt.app" + benign "AI Setup Prompt.txt"
#           (ZERO .command, .sh, or .webloc files!)
#
#   scripts/build_dmg.sh             build, sign, and notarize when credentials are set
#   scripts/build_dmg.sh --check     then run scripts/check_dmg.sh on the result
#   scripts/build_dmg.sh --app       stop at the signed app, in app/build/xdive.app (`make app`)
#   scripts/build_dmg.sh --from=APP  sign and pack an app that --app built from this commit, perhaps on another Mac
#
# The build machine needs Rust and the Command Line Tools with Swift 6 (their Python
# runs the helper). Signing and notarization are driven by environment
# variables (names only below, values never printed):
#
#   XDIVE_SIGN_ID             "Developer ID Application: Name (TEAMID)", in the login keychain
#   XDIVE_SIGNING=stable      no Developer ID: this Mac's own identity (as make app), for this Mac only
#   XDIVE_NOTARY_PROFILE      notarytool keychain profile (xcrun notarytool store-credentials NAME)
#     or XDIVE_NOTARY_KEY + XDIVE_NOTARY_KEY_ID + XDIVE_NOTARY_ISSUER (App Store Connect API key)
#     or XDIVE_NOTARY_COMMAND: a program that notarizes the file it is given, for a key kept in a vault
#
# Output: dist/xdive.dmg, dist/SHA256SUMS.
# Intermediate files: build/dmg/ (XDIVE_DMG_WORK to move it).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_P="$(cd "$ROOT" && pwd -P)"
HOME_P="$(cd "$HOME" && pwd -P)"
WORK="${XDIVE_DMG_WORK:-$ROOT/build/dmg}"
DIST="${XDIVE_DMG_DIST:-$ROOT/dist}"
DMG="$DIST/xdive.dmg"
CHECK=0
APP_ONLY=0
FROM=""
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    --app) APP_ONLY=1 ;;
    --from=*) FROM="${arg#--from=}" ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)"; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }
START=$(date +%s)

[ "$(uname -s)" = Darwin ] || fail "the DMG is built on macOS"
[ "$(uname -m)" = arm64 ] || fail "the bundled runtime is Apple silicon only for now; build on an Apple silicon Mac"
command -v swift >/dev/null 2>&1 || fail "Swift is missing on this build machine: xcode-select --install"
command -v cargo >/dev/null 2>&1 || fail "Rust is missing on this build machine: https://rustup.rs"

pick_python() {
  for p in "$ROOT/.venv/bin/python" "$(command -v python3.13 || true)" "$(command -v python3.12 || true)" \
           "$(command -v python3.11 || true)" "$(command -v python3 || true)"; do
    [ -n "$p" ] && [ -x "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
      echo "$p"; return 0
    fi
  done
  return 1
}
HOST_PY="$(pick_python)" || fail "the build helper needs the Python in the Command Line Tools: xcode-select --install"
HELPER="$ROOT/scripts/dmg_brain.py"
BOOTSTRAP_TOOL="$ROOT/tools/bootstrap-a-workspace-in-one-step"
MANIFEST_JSON="$BOOTSTRAP_TOOL/read-data/bootstrap-manifest.json"
DMG_LAYOUT_JSON="$BOOTSTRAP_TOOL/read-data/dmg-window-layout.json"
DMG_HELPER_SRC="$BOOTSTRAP_TOOL/do-work/dmg-helper"

[ -f "$MANIFEST_JSON" ] || fail "missing canonical bootstrap manifest at $MANIFEST_JSON"
[ -d "$DMG_HELPER_SRC" ] || fail "missing pure-Swift DMG helper source at $DMG_HELPER_SRC"

# XDIVE_SIGNING=stable without XDIVE_SIGN_ID: sign with this Mac's own identity (app/scripts/local-identity.sh,
# as `make app` does), so an install from this DMG keeps its macOS permissions across rebuilds. Its keychain
# is on the search list only while this script runs.
case "${XDIVE_SIGNING:-adhoc}" in
  adhoc|stable) ;;
  *) fail "XDIVE_SIGNING must be adhoc or stable, not $XDIVE_SIGNING" ;;
esac
if [ -z "${XDIVE_SIGN_ID:-}" ] && [ "${XDIVE_SIGNING:-adhoc}" = stable ]; then
  . "$ROOT/app/scripts/local-identity.sh"
  use_local_identity
  export XDIVE_LOCAL_IDENTITY="$LOCAL_ID"
fi

MODE="$("$HOST_PY" "$HELPER" plan --field mode)"
IDENTITY="$("$HOST_PY" "$HELPER" plan --field identity)"
WHY="$("$HOST_PY" "$HELPER" plan --field why)"
step "Release plan: $MODE ($WHY)"
[ "$MODE" != error ] || fail "$WHY"

# ---------------------------------------------------------------- app
# Only `make app-debug` asks for a debug build. A DMG is always a release build.
CONFIG=release
[ "$APP_ONLY" = 0 ] || CONFIG="${XDIVE_CONFIG:-release}"
mkdir -p "$WORK" "$DIST"
STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
APP="$STAGE/xdive.app"
if [ -n "$FROM" ]; then
step "xdive.app, built before by --app: $FROM"
BUILT_FROM="$(/usr/libexec/PlistBuddy -c 'Print :XdiveGitSHA' "$FROM/Contents/Info.plist")"
case "$(git -C "$ROOT" rev-parse HEAD)" in "$BUILT_FROM"*) ;; *) fail "$FROM is from $BUILT_FROM, not from this commit" ;; esac
ditto "$FROM" "$APP"
else
step "xdive.app ($CONFIG build)"
# Built ad hoc here; the signing step below signs everything with the planned identity.
XDIVE_CONFIG="$CONFIG" XDIVE_SIGNING=adhoc "$ROOT/app/scripts/bundle.sh"
ditto "$ROOT/app/build/xdive.app" "$APP"
# Debug symbols carry this machine's build paths (object files, home folder):
# strip them before signing. check_dmg.sh greps the result for the build root.
strip -S "$APP/Contents/MacOS/xdive"

# ---------------------------------------------------------------- native engines
step "Native Rust engines (Contents/Frameworks + xdive-service; no bundled Python)"
rm -rf "$APP/Contents/Resources/brain/python" "$APP/Contents/Resources/brain/src"
"$HOST_PY" "$HELPER" stage-native --app "$APP"
[ ! -f "$APP/Contents/MacOS/xdive-service" ] || strip -S "$APP/Contents/MacOS/xdive-service"
[ ! -f "$APP/Contents/MacOS/xdive-local-session" ] || strip -S "$APP/Contents/MacOS/xdive-local-session"
# Built every time, so the app never carries an old copy.
ANE_PKG="$ROOT/tools/talk-to-my-ais-by-voice/do-work/coreml-ane"
swift build -c release --package-path "$ANE_PKG" --product xdive_parakeet_ane
ANE_DYLIB="$APP/Contents/Frameworks/libxdive_parakeet_ane.dylib"
cp -f "$ANE_PKG/.build/release/libxdive_parakeet_ane.dylib" "$ANE_DYLIB"
chmod u+w "$ANE_DYLIB"
install_name_tool -id "@rpath/libxdive_parakeet_ane.dylib" "$ANE_DYLIB"
strip -S "$ANE_DYLIB"
step "The voice (xdive-voice)"
"$ROOT/scripts/stage-voice.sh" "$APP"
[ -f "$APP/Contents/Frameworks/libonnxruntime.dylib" ] ||
  echo "    note: ONNX Runtime was not found, so speech on this Mac stays off. brew install onnxruntime, then build again."

step "Licences of xdive and of the code it is built on"
OWN="$APP/Contents/Resources/licences/xdive"
mkdir -p "$OWN"
cp "$ROOT/LICENSE" "$ROOT"/LICENSE-UPSTREAM-* "$ROOT/tools/agent-cursor/LICENSE-OpenSkydive" \
  "$ROOT/docs/THIRD_PARTY_NOTICES_PHONE_CONTROL.md" "$OWN/"
cp "$ROOT/tools/read-silently-mouthed-words-from-headphone-motion/do-work/third-party-licences.txt" "$OWN/LICENSE-silent-speech.txt"
cp "$ROOT/app/licences/speech-models.txt" "$ROOT/app/licences/first-minute.txt" "$APP/Contents/Resources/licences/"
# Who made the songs, sounds, pictures and letters of the moments.
MOMENTS="$APP/Contents/Resources/licences/moments"
mkdir -p "$MOMENTS"
cp "$ROOT/tools/play-moments/pieces/made-by.txt" "$MOMENTS/"
cp "$ROOT/tools/play-moments/pieces/pictures/emoji/LICENSE" "$MOMENTS/LICENSE-fluent-emoji.txt"
cp "$ROOT"/tools/play-moments/show/looks/fonts/licences/LICENSE-*.txt "$MOMENTS/"

step "Tool data the app reads at runtime"
"$ROOT/scripts/stage-tool-data.sh" "$APP"
fi

# Re-stage from verified archives even for --from, before signing all nested code.
"$HOST_PY" "$ROOT/scripts/stage_voice_runtime.py" "$APP"
step "Signature (xdive.app)"
LOCAL_FLAG=""
[ "$MODE" = local ] && LOCAL_FLAG="--local"
# shellcheck disable=SC2086
"$HOST_PY" "$HELPER" sign --app "$APP" --identity "$IDENTITY" --work "$WORK" $LOCAL_FLAG

# The small app on the disk image that copies the setup prompt. `--app` compiles it too, for a later `--from`.
compile_helper() {
  HELPER_TMP="$(mktemp -d /tmp/xdive-copy-prompt-build.XXXXXX)"
  ditto "$DMG_HELPER_SRC" "$HELPER_TMP/src"
  swift build -c release \
    --package-path "$HELPER_TMP/src" \
    --scratch-path "$HELPER_TMP/out" \
    -Xswiftc -file-prefix-map -Xswiftc "$HELPER_TMP=/build" \
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT=." \
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT_P=." \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME=/build" \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME_P=/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$HELPER_TMP=/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$HOME=/build"
  HELPER_BIN="$HELPER_TMP/out/release/CopySetupPromptApp"
}

if [ "$APP_ONLY" = 1 ]; then
  BUILT="$ROOT/app/build/xdive.app"
  chmod -R u+w "$BUILT"
  rm -rf "$BUILT"
  ditto "$APP" "$BUILT"
  compile_helper
  cp "$HELPER_BIN" "$ROOT/app/build/CopySetupPromptApp"
  rm -rf "$HELPER_TMP"
  step "Built app/build/xdive.app in $(($(date +%s) - START)) s"
  exit 0
fi

# ---------------------------------------------------------------- step 2 helper app (translocation-safe pure Swift)
step "Step 2 helper: Copy AI Setup Prompt.app (pure Swift, translocation-safe)"
HELPER_APP="$STAGE/Copy AI Setup Prompt.app"
if [ -n "$FROM" ] && [ -x "$(dirname "$FROM")/CopySetupPromptApp" ]; then
  HELPER_BIN="$(dirname "$FROM")/CopySetupPromptApp"  # compiled together with the app that came in
else
  compile_helper
fi
mkdir -p "$HELPER_APP/Contents/MacOS" "$HELPER_APP/Contents/Resources"
cp "$HELPER_BIN" "$HELPER_APP/Contents/MacOS/CopySetupPromptApp"
strip -S "$HELPER_APP/Contents/MacOS/CopySetupPromptApp"
cp "$DMG_HELPER_SRC/Info.plist" "$HELPER_APP/Contents/Info.plist"
cp "$MANIFEST_JSON" "$HELPER_APP/Contents/Resources/bootstrap-manifest.json"
printf 'APPL????' > "$HELPER_APP/Contents/PkgInfo"
[ -z "${HELPER_TMP:-}" ] || rm -rf "$HELPER_TMP"
plutil -lint "$HELPER_APP/Contents/Info.plist" >/dev/null

# Benign plain-text fallback (0 Gatekeeper dialogs, inspectable/accessible)
PROMPT_TXT="$STAGE/AI Setup Prompt.txt"
"$HOST_PY" - "$MANIFEST_JSON" "$PROMPT_TXT" <<'PYEOF'
import json, sys
from pathlib import Path
m = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
prompt = m["ai_setup_prompt"].strip()
body = (
    "Paste this prompt into Claude Code, Codex, Cursor, Antigravity, or any AI chat:\n\n"
    f"{prompt}\n"
)
Path(sys.argv[2]).write_text(body, encoding="utf-8")
PYEOF

# ---------------------------------------------------------------- signing
step "Signature (Copy AI Setup Prompt.app)"
if [ -n "$IDENTITY" ]; then
  if [ "$MODE" = local ]; then
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$HELPER_APP"
  else
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$HELPER_APP"
  fi
else
  codesign --force --options runtime --sign - "$HELPER_APP"
fi
codesign --verify --deep --strict "$HELPER_APP"

# Every build, not only with --check: a DMG never ships with this machine's paths.
step "Leak check (xdive.app + Copy AI Setup Prompt.app)"
"$HOST_PY" "$HELPER" leaks --app "$APP"
if grep -r -l -a -F -e "$ROOT" -e "$ROOT_P" -e "$HOME" -e "$HOME_P" "$HELPER_APP" >/dev/null 2>&1; then
  fail "build or home path leaked into Copy AI Setup Prompt.app"
fi

notarize() (  # file
  if [ -n "${XDIVE_NOTARY_COMMAND:-}" ]; then "$XDIVE_NOTARY_COMMAND" "$1"; exit; fi
  NOTARY_ARGS="$("$HOST_PY" "$HELPER" plan --field notary)"
  # One argument per line. Treat any wildcard characters in paths literally.
  IFS='
'
  set -f
  # shellcheck disable=SC2086
  xcrun notarytool submit "$1" $NOTARY_ARGS --wait --timeout 30m
)

if [ "$MODE" = notarize ]; then
  step "Notarize and staple both apps"
  ZIP="$WORK/xdive-notarize.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  xcrun stapler staple "$APP"
  rm -f "$ZIP"

  HELPER_ZIP="$WORK/copy-setup-prompt-notarize.zip"
  rm -f "$HELPER_ZIP"
  ditto -c -k --keepParent "$HELPER_APP" "$HELPER_ZIP"
  notarize "$HELPER_ZIP"
  xcrun stapler staple "$HELPER_APP"
  rm -f "$HELPER_ZIP"
fi

# ---------------------------------------------------------------- dmg (Tahoe-clean 2-step layout)
step "xdive.dmg (Tahoe-clean 2-step layout)"
ROOTDIR="$WORK/dmgroot"
rm -rf "$ROOTDIR" "$DMG"
mkdir -p "$ROOTDIR"
ditto "$APP" "$ROOTDIR/xdive.app"
ln -s /Applications "$ROOTDIR/Applications"
ditto "$HELPER_APP" "$ROOTDIR/Copy AI Setup Prompt.app"
cp "$PROMPT_TXT" "$ROOTDIR/AI Setup Prompt.txt"

# Hard Gatekeeper ban: NEVER ship .command, .sh, or .webloc inside the DMG
if find "$ROOTDIR" -maxdepth 2 \( -name '*.command' -o -name '*.sh' -o -name '*.webloc' \) | grep -q .; then
  fail "forbidden .command/.sh/.webloc file found in DMG staging root"
fi

if "$HOST_PY" -c "import dmgbuild" 2>/dev/null; then
  step "Building 2-step Retina DMG via dmgbuild (MIT)"
  DMGBUILD_SETTINGS="$WORK/dmgbuild_settings.py"
  "$HOST_PY" - "$DMG_LAYOUT_JSON" "$ROOTDIR" "$DMGBUILD_SETTINGS" <<'PYEOF'
import json, sys
from pathlib import Path

layout = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
rootdir = Path(sys.argv[2])
out_py = Path(sys.argv[3])

icon_locations = {}
for s in layout.get("steps", []):
    for item in s.get("items", []):
        icon_locations[item["name"]] = (int(item["x"]), int(item["y"]))

win = layout.get("window", {"x": 200, "y": 140, "width": 660, "height": 420})
settings = f"""# Auto-generated from read-data/dmg-window-layout.json
format = {layout.get("format", "ULMO")!r}
filesystem = {layout.get("filesystem", "APFS")!r}
files = [
    {str(rootdir / "xdive.app")!r},
    {str(rootdir / "Copy AI Setup Prompt.app")!r},
    {str(rootdir / "AI Setup Prompt.txt")!r},
]
symlinks = {{"Applications": "/Applications"}}
icon_locations = {icon_locations!r}
window_rect = (({int(win["x"])}, {int(win["y"])}), ({int(win["width"])}, {int(win["height"])}))
icon_size = {int(layout.get("icon_size", 96))}
text_size = {int(layout.get("text_size", 13))}
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
"""
out_py.write_text(settings, encoding="utf-8")
PYEOF
  "$HOST_PY" -m dmgbuild -s "$DMGBUILD_SETTINGS" "xdive" "$DMG"
else
  echo "    dmgbuild not installed; building clean 2-step APFS/ULMO DMG via hdiutil"
  # Packed by one task: several leave gaps between their parts, up to 17 MB of them on a busy Mac.
  hdiutil create -quiet -volname xdive -srcfolder "$ROOTDIR" -fs APFS -format UDRO -ov "$DMG.plain.dmg"
  hdiutil convert "$DMG.plain.dmg" -quiet -format ULMO -tasks 1 -ov -o "$DMG"
  rm "$DMG.plain.dmg"
fi
rm -rf "$ROOTDIR"

if [ -n "$IDENTITY" ]; then
  if [ "$MODE" = local ]; then
    codesign --force --timestamp=none --sign "$IDENTITY" "$DMG"
  else
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"
  fi
fi
if [ "$MODE" = notarize ]; then
  step "Notarize and staple the DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose "$DMG"
fi
hdiutil verify -quiet "$DMG"
( cd "$DIST" && shasum -a 256 xdive.dmg > SHA256SUMS )

# ---------------------------------------------------------------- done
END=$(date +%s)
SIZE=$(du -h "$DMG" | cut -f1 | tr -d ' ')
step "Built $DMG ($SIZE) in $((END - START)) s"
cat "$DIST/SHA256SUMS"
case "$MODE" in
  notarize) echo "    Developer ID signed, notarized and stapled (xdive.app, Copy AI Setup Prompt.app, and DMG)." ;;
  signed)
    echo "    Developer ID signed. NOTARIZATION SKIPPED: $WHY."
    echo "    Gatekeeper will block downloaded copies on other Macs until notarized." ;;
  *)
    echo "    Locally/ad-hoc signed. NOTARIZATION SKIPPED: $WHY."
    echo "    Fine on this Mac; on macOS 15+/26 Tahoe, an un-notarized downloaded copy requires"
    echo "    System Settings > Privacy & Security > Open Anyway (or Developer ID notarization)." ;;
esac
echo "    Check it: scripts/check_dmg.sh $DMG"
if [ "$CHECK" = 1 ]; then
  "$ROOT/scripts/check_dmg.sh" "$DMG"
fi
