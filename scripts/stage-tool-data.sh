#!/usr/bin/env bash
# The one list of tool data the packaged app reads at runtime, copied from tools/ into
# APP/Contents/Resources/brain/tools. The local install and the release DMG both run it,
# and check_dmg.sh compares a DMG against it. A missing source stops the build, and so does a file
# the app or service names at runtime, or a packed page loads, that is not in the list.
#   scripts/stage-tool-data.sh APP
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:?usage: stage-tool-data.sh APP}/Contents/Resources/brain/tools"
if [ -e "$DEST" ]; then chmod -R u+w "$DEST"; rm -rf "$DEST"; fi
mkdir -p "$DEST"
cd "$ROOT/tools"
for item in \
  screens/what-this-tool-does-and-how-to-run-it.json \
  screens/read-data/provider-icons.json \
  play-moments/show \
  play-moments/do-work/{moments,takes}.mjs \
  play-moments/built-stored-bytes \
  play-moments/pieces \
  screens/read-data/device-mirrors-and-sync.json \
  screens/read-data/screen-flows/*.json \
  screens/show/*.mjs \
  screens/show/*.ts \
  screens/show/built/screen-layer-host.{html,js,css} \
  talk-to-my-ais-by-voice/read-data/turn-routing.json \
  talk-to-my-ais-by-voice/read-data/voice-engines.json \
  talk-to-my-ais-by-voice/read-data/tts-engines.json \
  talk-to-my-ais-by-voice/read-data/transport-adapters.json \
  talk-to-my-ais-by-voice/read-data/models/potion32m_pure_turn.{onnx,meta.json} \
  route-model-calls/read-data/action-execution-ladder.json \
  route-model-calls/read-data/target-resolver-policy.json \
  route-model-calls/read-data/check-verifier-policy.json \
  route-model-calls/read-data/multimodal-endpoints.json \
  route-model-calls/read-data/vendors.json \
  talk-to-my-ais-by-voice/read-data/peer-presets.json \
  share-cursors-between-people-and-computers/read-data/default-gestures.json \
  share-cursors-between-people-and-computers/read-data/gesture-template-pool.json \
  operate-a-computer-screen/read-data/escalation-policy.json \
  tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json \
  tell-our-own-voice-from-what-was-heard/read-data/heard-echo.mjs \
  place-stickers-and-gifs-on-a-layer/read-data \
  route-model-calls/read-data/agent-harnesses.json \
  capture-and-play-live-audio/read-data/{chimes,sound-design-catalog,sound-gestures}.json \
  capture-and-play-live-audio/read-data/sound-packs \
  capture-the-screen/read-data/surface-providers.json \
  act-on-what-any-device-sees/read-data/camera-bus.json \
  agent-cursor/read-data/cursor-collection.json \
  bootstrap-a-workspace-in-one-step/read-data/bootstrap-manifest.json \
  keep-a-space-board/read-data/item-kinds.json \
  keep-lists-of-rows/read-data/ready-made-groups-for-ais.json \
  screens/read-data/screen-layer-kinds.json \
  say-which-device-has-attention/read-data/{remote-computer-reach-policy,reply-follow-policy,output-routing-policy,output-sinks-catalog}.json \
  share-cursors-between-people-and-computers/read-data/space-layer-policy.json \
  share-live-screens-and-surfaces/do-work/*.mjs \
  share-live-screens-and-surfaces/read-data \
  share-live-screens-and-surfaces/show/viewer.{html,js} \
  talk-to-my-ais-by-voice/read-data/modality-routing-policy.json \
  read-the-newest-seeds-about-a-subject/read-data/seed_citations.py
do
  [ -e "$item" ] || { echo "FATAL: missing tool data tools/$item" >&2; exit 1; }
  mkdir -p "$DEST/$(dirname "$item")"
  cp -R "$item" "$DEST/$item"
done
# Dereference the room viewer's link to the app's source before packaging it.
cp -L share-live-screens-and-surfaces/show/xdive-mark.png "$DEST/share-live-screens-and-surfaces/show/xdive-mark.png"
# Stage starter Direct Plane compiled-bindings DATA so offline/first-run apps never start with zero bindings.
cp "$ROOT/crates/xdive-service/read-data/compiled-bindings.json" "${1}/Contents/Resources/compiled-bindings.json"

# Compiled libraries ship in Contents/Frameworks, so build outputs are left out here.
named() {
  grep -rhoE '"(Contents/Resources/brain/)?tools/[A-Za-z0-9_./-]+"' "$ROOT/crates/xdive-service/src" "$ROOT/app/Sources" \
    --include='*.rs' --include='*.swift' | sed -E 's#"##g; s#^(Contents/Resources/brain/)?tools/##' | grep -vE '\.dylib$' | sort -u |
  while read -r path; do
    if [ -e "$path" ] && [ ! -e "$DEST/$path" ]; then echo "tools/$path"; fi
  done
}
# The app's tests read tools/ itself, so only this one notices what a page loads and the app doesn't have.
loaded() {
  (cd "$DEST" && grep -roE "(from|import)[[:space:]]*\(?[[:space:]]*['\"]\.{1,2}/[^'\"]+['\"]" --include='*.mjs' --include='*.js' --include='*.html' .) |
    sed -E "s#^\./([^:]+):.*['\"]([^'\"]+)['\"]\$#\1 \2#" | sort -u |
  while read -r page wanted; do
    if [ ! -e "$DEST/$(dirname "$page")/${wanted%%\?*}" ]; then echo "tools/$page loads $wanted"; fi
  done
}
unlisted="$(named; loaded)"
[ -z "$unlisted" ] || { printf 'FATAL: read at runtime but not packaged:\n%s\n' "$unlisted" >&2; exit 1; }
