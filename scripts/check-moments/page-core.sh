#!/bin/bash
# The core for pages. CORE=built makes it from the source beside it, otherwise the one that ships is tested.
if [ "${CORE:-shipped}" = built ]; then
  export RUSTUP_TOOLCHAIN=1.93.0; { rustup toolchain install 1.93.0 --profile minimal -t wasm32-unknown-unknown && node tools/play-moments/do-work/build.mjs; } > "$HOME/page-core.txt" 2>&1 || { tail -30 "$HOME/page-core.txt"; exit 1; }
fi
echo "the core for pages (${CORE:-shipped}): $(shasum -a 256 tools/play-moments/built-stored-bytes/play_moments.wasm | cut -c1-16)"
