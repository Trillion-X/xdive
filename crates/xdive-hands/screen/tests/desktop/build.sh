#!/bin/sh
# Builds the tests for Linux in a container, for run.sh. build.sh <the folder they go to>. The volume keeps what was
# built for the next time, for one source only: docker volume rm xdive-screen-build. Another
# source needs a VOLUME of its own.
HERE=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1" && OUT=$(cd "$1" && pwd) || exit 1
exec docker run --rm --init --cpus "${CPUS:-6}" --memory 10g -v "${VOLUME:-xdive-screen-build}":/v -v "$HERE/../../..":/c:ro -v "$OUT":/out -e CARGO_HOME=/v/cargo -e CARGO_TARGET_DIR=/v/target \
  -e RUSTUP_TOOLCHAIN=1.95.0 -w /c/screen rust:1.95.0-bookworm sh -ec '
  apt-get update -q >/dev/null; apt-get install -y -q --no-install-recommends libx11-dev libxi-dev libxkbcommon-dev libxkbcommon-x11-dev >/dev/null
  cargo fetch -q --locked; python3 -I /c/screen/tests/driver.py /v/cargo/git/checkouts/cua-*/*/libs/cua-driver/rust/crates
  cargo test --no-run --locked --message-format json >/v/built.json
  rm -f /out/lib /out/desktop
  for name in xdive_hands_screen desktop; do
    p=$(grep "\"name\":\"$name\"" /v/built.json | grep -o "\"executable\":\"[^\"]*\"" | tail -1 | cut -d\" -f4)
    [ -n "$p" ] && cp "$p" "/out/$([ $name = desktop ] && echo desktop || echo lib)"
  done; ls -la /out'
