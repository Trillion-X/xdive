#!/bin/sh
# Run from a checkout with the pinned WebRTC framework, or pass its parent directory.
set -eu
cd "$(dirname "$0")/.."
frameworks=${1:-.build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64}
frameworks=$(cd "$frameworks" && pwd)
mkdir -p .build
work=$(mktemp -d .build/encoder-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
# In the same file, test extensions can stall the private chip queue without exposing it to the app.
cat "${2:-Sources/XdiveClient/SharedVideoEncoder.swift}" scripts/test-encoder-backpressure.swift > "$work/Test.swift"
swiftc -parse-as-library -swift-version 5 -F "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" "$work/Test.swift" -o "$work/test"
status=0
"$work/test" || status=1
"$work/test" chip || status=1
exit "$status"
