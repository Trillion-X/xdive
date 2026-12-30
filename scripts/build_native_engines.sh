#!/bin/sh
# Build the native arm64 Rust engines: xdive-service, and the tool dylibs that the app or the service loads (only those)
# with reproducible --remap-path-prefix flags (zero $HOME / build-root string leaks)
# and @rpath install names, then optionally stage them into an .app bundle's
# Contents/Frameworks/ and Contents/MacOS/.
#
# Usage:
#   scripts/build_native_engines.sh                   build the dylibs + xdive-service in place
#   scripts/build_native_engines.sh --stage APP       build and stage into APP/Contents/{Frameworks,MacOS}
#   scripts/build_native_engines.sh --verify-only     verify existing release artifacts have @rpath & 0 leaks
#   scripts/build_native_engines.sh --for-tests       only the dylibs, where the service's tests find them (also on Linux)
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_P="$(cd "$ROOT" && pwd -P)"
HOME_P="$(cd "$HOME" && pwd -P)"

STAGE_APP=""
VERIFY_ONLY=0
FOR_TESTS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --stage)
      shift
      [ $# -gt 0 ] || { echo "error: --stage requires an .app path" >&2; exit 2; }
      STAGE_APP="$1"
      ;;
    --verify-only)
      VERIFY_ONLY=1
      ;;
    --for-tests)
      FOR_TESTS=1
      ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

step() { printf '==> %s\n' "$1"; }
fail() { printf 'error: %s\n' "$1" >&2; exit 1; }

# Remap both logical and realpath $HOME and $ROOT so panic/registry paths never leak
# build-machine paths into release Mach-O binaries or dylibs. Debug symbols are taken out below, by Apple's strip:
# Rust's own strip step leaves some libraries in a shape that macOS 27 refuses to load when Xcode 27 built them.
REMAP_FLAGS="--remap-path-prefix=${ROOT}=/src --remap-path-prefix=${ROOT_P}=/src --remap-path-prefix=${HOME}=/src --remap-path-prefix=${HOME_P}=/src -C strip=none"

ENGINES="
tools/check-an-action-before-an-ai-takes-it/do-work/rust:libaction_gate.dylib
tools/talk-to-my-ais-by-voice/do-work/rust:libturn_router.dylib
tools/share-cursors-between-people-and-computers/do-work/rust:libspace_layer_engine.dylib
tools/keep-and-wake-ai-sessions-on-this-computer/do-work/rust:libwake_hearing_engine.dylib
tools/addressed-marks/do-work/rust:libmarks_engine.dylib
tools/share-live-data-between-programs/do-work/rust:libshare_live_data.dylib
tools/capture-and-play-live-audio/do-work/rust:liblive_audio_dsp.dylib
tools/know-who-is-in-this/do-work/rust:libspeaker_attribution.dylib
tools/give-each-ai-a-name-and-voice/do-work/rust:libseat_assigner.dylib
tools/actor-rows-from-ai-sessions/do-work/rust:libactor_discovery.dylib
tools/decide-when-a-person-finished-talking/do-work/rust:libturn_detector.dylib
tools/person-profile/do-work/rust:libperson_profile.dylib
"

if [ "$FOR_TESTS" = 1 ]; then
  for entry in $ENGINES; do
    name="${entry##*:}"
    target="$ROOT/${entry%%:*}/target"
    step "Building $name for the tests"
    if [ "$(uname)" = Darwin ]; then # in place, so a debug build never lies where a release looks
      cargo build --quiet --release --manifest-path "$ROOT/${entry%%:*}/Cargo.toml" --target-dir "$target"
    else
      cargo build --quiet --manifest-path "$ROOT/${entry%%:*}/Cargo.toml" --target-dir "$target"
      mkdir -p "$target/release"
      cp -f "$target/debug/${name%.dylib}.so" "$target/release/$name" # the service asks for the Mac's name
    fi
  done
  exit 0
fi

build_one_dylib() {
  rel_dir="$1"
  dylib_name="$2"
  crate_dir="$ROOT/$rel_dir"
  target_dir="$crate_dir/target"
  out_dylib="$target_dir/release/$dylib_name"

  if [ "$VERIFY_ONLY" = 0 ]; then
    step "Building $dylib_name ($rel_dir)"
    RUSTFLAGS="$REMAP_FLAGS" cargo build --release \
      --manifest-path "$crate_dir/Cargo.toml" \
      --target-dir "$target_dir"
    [ -f "$out_dylib" ] || fail "missing built dylib: $out_dylib"
    install_name_tool -id "@rpath/$dylib_name" "$out_dylib"
    strip -x "$out_dylib" 2>/dev/null || true
  fi

  verify_macho "$out_dylib" "$dylib_name"
}

verify_macho() {
  bin_path="$1"
  expected_rpath_name="${2:-}"
  [ -f "$bin_path" ] || fail "missing artifact: $bin_path"

  if [ -n "$expected_rpath_name" ]; then
    actual_id="$(otool -D "$bin_path" | tail -n +2 | head -n 1 | tr -d '[:space:]')"
    if [ "$actual_id" != "@rpath/$expected_rpath_name" ]; then
      fail "$bin_path install name is '$actual_id', expected '@rpath/$expected_rpath_name'"
    fi
    # Built with Xcode 27, a library whose names begin off a multiple of 8 does not load ("mis-aligned LINKEDIT string pool").
    otool -l "$bin_path" | awk '$1 == "sdk" { sdk = $2 + 0 } $1 == "stroff" { off = $2 % 8 } END { exit (sdk >= 27 && off) }' ||
      fail "$bin_path would not load on macOS 27: its string pool is mis-aligned"
    # Loaded once, it shows whatever else macOS has against it. The line above is for a newer macOS than the one that builds.
    said="$(python3 -I -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1])' "$bin_path" 2>&1)" ||
      fail "macOS does not load $bin_path: $(printf '%s\n' "$said" | tail -n 1)"
  fi

  leaks_home="$(strings "$bin_path" | grep -F -c "$HOME" || true)"
  leaks_home_p="$(strings "$bin_path" | grep -F -c "$HOME_P" || true)"
  leaks_root="$(strings "$bin_path" | grep -F -c "$ROOT" || true)"
  if [ "$leaks_home" != 0 ] || [ "$leaks_home_p" != 0 ] || [ "$leaks_root" != 0 ]; then
    fail "$bin_path leaked build/home path (HOME=$leaks_home HOME_P=$leaks_home_p ROOT=$leaks_root)"
  fi
  printf '    ok: %s (0 path leaks%s)\n' \
    "$(basename "$bin_path")" \
    "$([ -n "$expected_rpath_name" ] && printf ', id=@rpath/%s' "$expected_rpath_name" || printf '')"
}

for entry in $ENGINES; do
  rel_dir="${entry%%:*}"
  dylib_name="${entry##*:}"
  build_one_dylib "$rel_dir" "$dylib_name"
done

SERVICE_DIR="$ROOT/crates/xdive-service"
SERVICE_TARGET="$SERVICE_DIR/target"
SERVICE_BIN="$SERVICE_TARGET/release/xdive-service"
LOCAL_SESSION_BIN="$SERVICE_TARGET/release/xdive-local-session"

if [ "$VERIFY_ONLY" = 0 ]; then
  step "Building xdive-service and xdive-local-session"
  RUSTFLAGS="$REMAP_FLAGS" cargo build --release \
    --manifest-path "$SERVICE_DIR/Cargo.toml" \
    --target-dir "$SERVICE_TARGET" \
    --bin xdive-service \
    --bin xdive-local-session
  [ -f "$SERVICE_BIN" ] || fail "missing built binary: $SERVICE_BIN"
  [ -f "$LOCAL_SESSION_BIN" ] || fail "missing built binary: $LOCAL_SESSION_BIN"
  strip -S "$SERVICE_BIN" 2>/dev/null || true
  strip -S "$LOCAL_SESSION_BIN" 2>/dev/null || true
fi

verify_macho "$SERVICE_BIN" ""
verify_macho "$LOCAL_SESSION_BIN" ""

if [ -n "$STAGE_APP" ]; then
  step "Staging native engines into $STAGE_APP/Contents/{Frameworks,MacOS}"
  mkdir -p "$STAGE_APP/Contents/Frameworks" "$STAGE_APP/Contents/MacOS"
  for entry in $ENGINES; do
    rel_dir="${entry%%:*}"
    dylib_name="${entry##*:}"
    src="$ROOT/$rel_dir/target/release/$dylib_name"
    cp -f "$src" "$STAGE_APP/Contents/Frameworks/$dylib_name"
    install_name_tool -id "@rpath/$dylib_name" "$STAGE_APP/Contents/Frameworks/$dylib_name"
  done
  ORT_SRC="${ORT_DYLIB_PATH:-}"
  if [ -z "$ORT_SRC" ] || [ ! -f "$ORT_SRC" ]; then
    for cand in \
      /opt/homebrew/lib/libonnxruntime.dylib \
      /usr/local/lib/libonnxruntime.dylib \
      /opt/homebrew/anaconda3/lib/python3.*/site-packages/onnxruntime/capi/libonnxruntime.*.dylib \
      "$HOME"/.xdive/lib/libonnxruntime*.dylib
    do
      if [ -f "$cand" ]; then
        ORT_SRC="$cand"
        break
      fi
    done
  fi
  if [ -n "$ORT_SRC" ] && [ -f "$ORT_SRC" ]; then
    cp -f "$ORT_SRC" "$STAGE_APP/Contents/Frameworks/libonnxruntime.dylib"
    chmod u+w "$STAGE_APP/Contents/Frameworks/libonnxruntime.dylib" 2>/dev/null || true
    install_name_tool -id "@rpath/libonnxruntime.dylib" "$STAGE_APP/Contents/Frameworks/libonnxruntime.dylib" 2>/dev/null || true
    # Its notices lie beside it, in the Python package and in Homebrew's folder alike.
    ORT_HOME="$(dirname "$(realpath "$ORT_SRC")")/.."
    [ -f "$ORT_HOME/LICENSE" ] || fail "no LICENSE beside $ORT_SRC, and xdive may not be given away without it"
    mkdir -p "$STAGE_APP/Contents/Resources/licences/onnxruntime"
    for notice in LICENSE ThirdPartyNotices.txt; do
      [ ! -f "$ORT_HOME/$notice" ] || cp -f "$ORT_HOME/$notice" "$STAGE_APP/Contents/Resources/licences/onnxruntime/"
    done
    step "Staged libonnxruntime.dylib into $STAGE_APP/Contents/Frameworks/"
  fi
  cp -f "$SERVICE_BIN" "$STAGE_APP/Contents/MacOS/xdive-service"
  chmod +x "$STAGE_APP/Contents/MacOS/xdive-service"
  # OP-W5 one-release compatibility. The target is relative so the signed app remains relocatable.
  ln -sfn xdive-service "$STAGE_APP/Contents/MacOS/xdive-daemon"
  cp -f "$LOCAL_SESSION_BIN" "$STAGE_APP/Contents/MacOS/xdive-local-session"
  chmod +x "$STAGE_APP/Contents/MacOS/xdive-local-session"
  step "Licences of the Rust libraries inside"
  set -- "$ROOT/crates/xdive-service/Cargo.toml" "$ROOT/tools/play-moments/do-work/rust/Cargo.toml"
  for entry in $ENGINES; do
    set -- "$@" "$ROOT/${entry%%:*}/Cargo.toml"
  done
  python3 -I "$ROOT/scripts/collect-licences.py" "$STAGE_APP/Contents/Resources/licences/rust/LICENSES.txt" "$@"
  step "Staged the native engine dylibs, xdive-service, and xdive-local-session into $STAGE_APP"
fi
