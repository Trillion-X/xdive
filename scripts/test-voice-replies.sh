#!/bin/sh
# test-voice-replies.sh [test name] : a spoken question is answered aloud to its end, from microphone samples to playback.
# Throwaway HOME, its own ports, no keys in the environment, no microphone, no sound. Needs xdive installed for its
# compiled sound libraries, which are not in git, and the speech models.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
crate="$root/crates/xdive-service"
real=$HOME
home=$(mktemp -d /tmp/xdive-voice-home.XXXXXX)
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/.cache" "$home/.xdive/models" "$home/Library/Application Support/xdive" "$home/libs"
ln -s "$real/.cache/huggingface" "$home/.cache/huggingface"
ln -s "$real/Library/Application Support/xdive/models" "$home/Library/Application Support/xdive/models"
ln -s "$real/.xdive/models/wespeaker_resnet34.onnx" "$home/.xdive/models/wespeaker_resnet34.onnx"
libs="$home/libs"
cp /Applications/xdive.app/Contents/Frameworks/*.dylib "$libs/"
# The sound detector comes from this checkout, so a change to it is what gets tested.
dsp="$root/tools/capture-and-play-live-audio/do-work/rust"
(cd "$dsp" && cargo build --release --lib) > "$home/dsp.log" 2>&1 || { tail -30 "$home/dsp.log"; exit 3; }
cp "${CARGO_TARGET_DIR:-$dsp/target}/release/liblive_audio_dsp.dylib" "$libs/"
bin=$(cd "$crate" && cargo test --release --test voice_reply_to_the_end --no-run --message-format=json 2>"$home/build.log" \
  | sed -n 's/.*"executable":"\([^"]*voice_reply_to_the_end[^"]*\)".*/\1/p' | tail -1) || true
[ -n "$bin" ] || { grep -v "^warning" "$home/build.log" | tail -60; exit 3; }
cd "$crate"
env -i HOME="$home" PATH="$PATH" TMPDIR="$home" NODE="$(command -v node)" STAND_IN_SPEECH="$crate/tests/stand-in-speech" \
  CARGO_MANIFEST_DIR="$crate" XDIVE_ROOT="$root" XDIVE_DISABLE_HOST_DISCOVERY=1 XDIVE_LITERT_DISABLE=1 \
  XDIVE_VOICE_PRINTS_PATH="$home/voice-print.json" \
  ORT_DYLIB_PATH="$libs/libonnxruntime.dylib" XDIVE_LIVE_AUDIO_DSP_DYLIB="$libs/liblive_audio_dsp.dylib" \
  XDIVE_SPEAKER_ATTRIBUTION_DYLIB="$libs/libspeaker_attribution.dylib" XDIVE_TURN_ROUTER_DYLIB="$libs/libturn_router.dylib" \
  XDIVE_WAKE_HEARING_DYLIB="$libs/libwake_hearing_engine.dylib" XDIVE_ACTION_GATE_DYLIB="$libs/libaction_gate.dylib" \
  "$bin" --ignored --test-threads=1 --nocapture "$@"
