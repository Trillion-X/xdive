#!/bin/sh
# From a fresh clone to a working xdive.app in one command.
#
#   scripts/install.sh            app/build/xdive.app (release build)
#   scripts/install.sh --debug    faster debug build of the Swift part
#   scripts/install.sh --open     open xdive.app when done
#   XDIVE_SIGNING=adhoc scripts/install.sh
#                                 ad-hoc signature (make app-adhoc)
#
# The app is signed with a stable identity by default, so macOS keeps its
# permissions when you rebuild (public #831; see app/scripts/bundle.sh for
# which identity, and the build output for how to undo it).
#
# Needs an Apple silicon Mac with macOS 14+, the Command Line Tools (Swift 6)
# and Rust. This only checks for them: scripts/build_dmg.sh --app makes the app,
# the same way the download is made. Nothing is installed system-wide and no
# key is asked for here.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

OPEN=0
for arg in "$@"; do
  case "$arg" in
    --debug) XDIVE_CONFIG=debug; export XDIVE_CONFIG ;;
    --open) OPEN=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)"; exit 2 ;;
  esac
done

fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || fail "xdive runs on macOS only."
[ "$(uname -m)" = arm64 ] || fail "xdive needs an Apple silicon Mac."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "xdive needs macOS 14 or newer (this Mac has $(sw_vers -productVersion))."
command -v swift >/dev/null 2>&1 || fail "Swift is missing. Install the Command Line Tools: xcode-select --install"
SWIFT_VERSION=$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\)\..*/\1/p' | head -1)
[ "${SWIFT_VERSION:-0}" -ge 6 ] || fail "Swift 6 or newer is needed (found: $(swift --version 2>&1 | head -1)). Update the Command Line Tools."
command -v cargo >/dev/null 2>&1 || fail "Rust is missing. Install it from https://rustup.rs, open a new terminal and run this again."

XDIVE_SIGNING="${XDIVE_SIGNING:-stable}" "$ROOT/scripts/build_dmg.sh" --app
echo "    make open      open it; the app starts its own service"
echo "    make doctor    say whether it runs and which permissions it has"
[ "$OPEN" = 0 ] || open "$ROOT/app/build/xdive.app"
