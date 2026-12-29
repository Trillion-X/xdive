#!/bin/sh
# Build xdive.app and FixtureApp.app into app/build/.
#
#   scripts/bundle.sh                  release build, ad-hoc signature
#   XDIVE_CONFIG=debug scripts/bundle.sh debug build (faster, smaller disk use)
#   XDIVE_SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/bundle.sh
#                                      Developer ID signature with hardened runtime
#                                      and a secure timestamp (ready to notarize)
#   XDIVE_SIGNING=stable scripts/bundle.sh
#                                      a stable identity, so macOS keeps the app's
#                                      privacy permissions across rebuilds (this Mac
#                                      only). `make app` uses this (public #831).
#                                      The identity is "xdive Local Signing", in its
#                                      own keychain (local-identity.sh).
#   XDIVE_SIGNING=adhoc (the default here, and `make app-adhoc`)
#                                      ad-hoc signature: every rebuild drops the
#                                      permissions. The DMG build (scripts/build_dmg.sh)
#                                      never uses a local identity.
#
# Notarization is a separate, manual step (xcrun notarytool); this script never
# uploads anything.
set -eu
cd "$(dirname "$0")/.."

CONFIG="${XDIVE_CONFIG:-release}"
SIGN_ID="${XDIVE_SIGN_ID:-}"
OUT="build"
# A secure timestamp needs a certificate Apple's timestamp server accepts; a local one has none.
TIMESTAMP="--timestamp"
SIGN_KC=""
SIGNING="${XDIVE_SIGNING:-adhoc}"
case "$SIGNING" in
  adhoc|stable) ;;
  *) echo "error: XDIVE_SIGNING must be adhoc or stable, not $SIGNING" >&2; exit 2 ;;
esac
SIGNED_WITH="the identity in XDIVE_SIGN_ID"
if [ -z "$SIGN_ID" ] && [ "$SIGNING" = stable ]; then
  . scripts/local-identity.sh
  use_local_identity
  SIGN_ID="$LOCAL_ID"
  SIGN_KC="$LOCAL_KC"
  TIMESTAMP="--timestamp=none"  # a local build needs no secure timestamp (and no network)
  SIGNED_WITH="the local identity \"$LOCAL_NAME\" (its own keychain, $LOCAL_KC)"
  echo "    While it builds, this keychain is added to your keychain search list (security list-keychains);"
  echo "    your list is put back when the build ends."
fi

sign_code() {  # [--entitlements FILE] PATH
  if [ -z "$SIGN_ID" ]; then
    codesign --force --options runtime --sign - "$@"
  elif [ -n "$SIGN_KC" ]; then
    codesign --keychain "$SIGN_KC" --force --options runtime "$TIMESTAMP" --sign "$SIGN_ID" "$@"
  else
    codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_ID" "$@"
  fi
}

REPO_ROOT="$(cd .. && pwd)"
REPO_ROOT_P="$(cd .. && pwd -P)"
HOME_P="$(cd "$HOME" && pwd -P)"
# Where the finished app keeps frameworks from packages (WebRTC).
FRAMEWORKS_PATH="-Xlinker -rpath -Xlinker @executable_path/../Frameworks"
if [ "$CONFIG" = release ]; then
  # Keep SwiftPM's build scratch outside $HOME and $REPO_ROOT so synthesized
  # resource_bundle_accessor.swift never embeds build-machine paths into the binary.
  SCRATCH_DIR="${XDIVE_SWIFT_SCRATCH:-/tmp/xdive-swift-build}"
  mkdir -p "$SCRATCH_DIR"
  set -- --scratch-path "$SCRATCH_DIR" \
    -Xswiftc -file-prefix-map -Xswiftc "$REPO_ROOT=." \
    -Xswiftc -file-prefix-map -Xswiftc "$REPO_ROOT_P=." \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME=/build" \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME_P=/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$REPO_ROOT=." \
    -Xswiftc -debug-prefix-map -Xswiftc "$REPO_ROOT_P=." \
    -Xswiftc -debug-prefix-map -Xswiftc "$HOME=/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$HOME_P=/build"
  echo "==> swift build -c $CONFIG (XdiveApp, FixtureApp, xdive-client; scratch=$SCRATCH_DIR)"
  # shellcheck disable=SC2086
  swift build -c "$CONFIG" "$@" $FRAMEWORKS_PATH --product XdiveApp
  swift build -c "$CONFIG" "$@" --product FixtureApp
  swift build -c "$CONFIG" "$@" --product xdive-client
  BIN="$(swift build -c "$CONFIG" --scratch-path "$SCRATCH_DIR" --show-bin-path)"
else
  echo "==> swift build -c $CONFIG (XdiveApp, FixtureApp, xdive-client)"
  # shellcheck disable=SC2086
  swift build -c "$CONFIG" $FRAMEWORKS_PATH --product XdiveApp
  swift build -c "$CONFIG" --product FixtureApp
  swift build -c "$CONFIG" --product xdive-client
  BIN="$(swift build -c "$CONFIG" --show-bin-path)"
fi

make_app() {
  # data: the app's own rows (talk-modes.json ...), copied into Contents/Resources as they are.
  name="$1"; exe="$2"; plist="$3"; ents="$4"; icon="${5:-}"; data="${6:-}"
  app="$OUT/$name.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$BIN/$exe" "$app/Contents/MacOS/$name"
  cp "$plist" "$app/Contents/Info.plist"
  git_sha="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || true)"
  build_date="$(date -u +%Y-%m-%d)"
  if [ -n "$git_sha" ]; then
    /usr/libexec/PlistBuddy -c "Delete :XdiveGitSHA" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :XdiveGitSHA string $git_sha" "$app/Contents/Info.plist"
    # The whole commit, and whether anything was changed since, so that every build can be told apart.
    git_dirty=false; [ -z "$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null)" ] || git_dirty=true
    /usr/libexec/PlistBuddy -c "Delete :GitCommit" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :GitCommit string $(git -C "$REPO_ROOT" rev-parse HEAD)" "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :GitDirty" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :GitDirty bool $git_dirty" "$app/Contents/Info.plist"
  fi
  if [ -n "$build_date" ]; then
    /usr/libexec/PlistBuddy -c "Delete :XdiveBuildDate" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :XdiveBuildDate string $build_date" "$app/Contents/Info.plist"
  fi
  if [ -n "$icon" ]; then
    cp "$icon" "$app/Contents/Resources/$(basename "$icon")"
  fi
  for file in $data; do
    cp "$file" "$app/Contents/Resources/$(basename "$file")"
  done
  if [ "$name" = xdive ]; then
    # SwiftPM resource bundles (e.g. xdive_XdiveClient.bundle containing official brand logos).
    for bundle in "$BIN"/*.bundle; do
      [ -d "$bundle" ] || continue
      ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
    done
    python3 "$REPO_ROOT/scripts/stage_voice_runtime.py" "$app"
    for lib in "$app/Contents/Frameworks"/*.dylib; do
      sign_code "$lib"
    done
    # Frameworks from packages (WebRTC): this chip only, no headers, with their licence.
    for framework in "$BIN"/*.framework; do
      [ -d "$framework" ] || continue
      fw="$(basename "$framework" .framework)"
      to="$app/Contents/Frameworks/$fw.framework"
      ditto --arch "$(uname -m)" "$framework" "$to"
      rm -rf "$to/Headers" "$to/Modules" "$to"/Versions/*/Headers "$to"/Versions/*/Modules
      mkdir -p "$app/Contents/Resources/licences/$fw"
      # Ours, when a package's own file leaves out what is compiled into it.
      from="licences/$fw"
      [ -d "$from" ] || from="$BIN/../../checkouts/$fw"
      cp "$from"/LICENSE* "$app/Contents/Resources/licences/$fw/"
      sign_code "$to"
    done
    if ls -d "$app/Contents/Frameworks"/*.framework >/dev/null 2>&1; then
      # Without a Developer ID there is no team ID, and macOS then refuses the app's own frameworks.
      if [ -z "$SIGN_ID" ] || [ -n "$SIGN_KC" ]; then
        cp "$ents" "$OUT/$name-local.entitlements"
        ents="$OUT/$name-local.entitlements"
        /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$ents"
      fi
    fi
  fi
  printf 'APPL????' > "$app/Contents/PkgInfo"
  sign_code --entitlements "$ents" "$app"
  codesign --verify --strict --deep "$app"
  echo "    built $app ($(codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Signature)' | tr '\n' ' '))"
}

mkdir -p "$OUT"
mkdir -p "$OUT"
python3 scripts/make_icon.py "$OUT/AppIcon.icns"
make_app "xdive" XdiveApp Resources/xdive-Info.plist Resources/xdive.entitlements "$OUT/AppIcon.icns" "Resources/talk-modes.json Resources/moments-on-a-mac.json"
make_app "FixtureApp" FixtureApp Resources/FixtureApp-Info.plist Resources/FixtureApp.entitlements
# Headless client next to the apps, same signature.
cp "$BIN/xdive-client" "$OUT/xdive-client"
sign_code "$OUT/xdive-client"

plutil -lint "$OUT/xdive.app/Contents/Info.plist" "$OUT/FixtureApp.app/Contents/Info.plist" >/dev/null
echo "==> done: $OUT/xdive.app $OUT/FixtureApp.app $OUT/xdive-client"
if [ -z "$SIGN_ID" ]; then
  echo "    signing: ad hoc. Each rebuild drops macOS permissions (Screen Recording, Accessibility, Microphone)."
  echo "    make app signs with a stable identity so they stay; XDIVE_SIGN_ID signs with a Developer ID (docs/app.md)."
elif [ -n "$SIGN_KC" ]; then
  echo "    signing: $SIGNED_WITH."
  echo "    Why: macOS ties Screen Recording, Accessibility and Microphone to the signature, so with a stable"
  echo "    one they survive rebuilds. Builds signed this way run only on this Mac."
  echo "    Undo: make app-adhoc (ad-hoc signature, permissions drop on each rebuild)."
  echo "    Remove the local identity: make forget-signing (then allow xdive again after the next build)."
fi
