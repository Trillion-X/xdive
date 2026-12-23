#!/usr/bin/env bash
# The one list of tool data the packaged app reads at runtime, copied from tools/ into
# APP/Contents/Resources/brain/tools. The local install and the release DMG both run it,
# and check_dmg.sh compares a DMG against it. A missing source stops the build.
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
  screens/read-data/device-mirrors-and-sync.json \
  screens/read-data/screen-flows/*.json \
  screens/show/*.mjs \
  screens/show/*.ts \
  screens/show/built/screen-layer-host.{html,js,css} \
  talk-to-my-ais-by-voice/read-data/turn-routing.json \
  talk-to-my-ais-by-voice/read-data/voice-engines.json \
  talk-to-my-ais-by-voice/read-data/tts-engines.json \
  talk-to-my-ais-by-voice/read-data/standing-rule-triggers.json \
  talk-to-my-ais-by-voice/read-data/transport-adapters.json \
  talk-to-my-ais-by-voice/read-data/models/* \
  route-model-calls/read-data/action-execution-ladder.json \
  route-model-calls/read-data/target-resolver-policy.json \
  route-model-calls/read-data/check-verifier-policy.json \
  route-model-calls/read-data/multimodal-endpoints.json \
  route-model-calls/read-data/byo-providers.json \
  route-model-calls/read-data/vendors.json \
  route-model-calls/read-data/model-picks.json \
  talk-to-my-ais-by-voice/read-data/peer-presets.json \
  share-cursors-between-people-and-computers/read-data/default-gestures.json \
  operate-a-computer-screen/read-data/escalation-policy.json \
  let-an-ai-write-a-guided-tour-for-the-moment/read-data/tutor-preset.json \
  tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json \
  tell-our-own-voice-from-what-was-heard/read-data/heard-echo.mjs \
  place-stickers-and-gifs-on-a-layer/read-data
do
  [ -e "$item" ] || { echo "FATAL: missing tool data tools/$item" >&2; exit 1; }
  mkdir -p "$DEST/$(dirname "$item")"
  cp -R "$item" "$DEST/$item"
done
