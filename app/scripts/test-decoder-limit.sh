#!/bin/sh
# Run from a checkout with the pinned WebRTC framework, or pass its parent directory.
set -eu
cd "$(dirname "$0")/.."
frameworks=${1:-.build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64}
frameworks=$(cd "$frameworks" && pwd)
decoder_file=${2:-Sources/XdiveClient/VideoDecoders.swift}
mkdir -p .build
work=$(mktemp -d .build/decoder-limit.XXXXXX)
trap 'rm -rf "$work"' EXIT
cat "$decoder_file" scripts/test-decoder-limit.swift > "$work/DecoderTest.swift"
nice -n 15 swiftc -parse-as-library -swift-version 5 -F "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" \
  Sources/XdiveClient/SharedVideoEncoder.swift "$work/DecoderTest.swift" -o "$work/test"
"$work/test"
