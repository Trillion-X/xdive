#!/bin/sh
# Run from a checkout with the pinned WebRTC framework, or pass its parent directory.
set -eu
cd "$(dirname "$0")/.."
frameworks=${1:-.build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64}
frameworks=$(cd "$frameworks" && pwd)
source_file=${2:-Sources/XdiveClient/SharedVideoEncoder.swift}
only=${3:-all}
mkdir -p .build
work=$(mktemp -d .build/encoder-faults.XXXXXX)
trap 'rm -rf "$work"' EXIT
cat "$source_file" scripts/test-encoder-faults.swift > "$work/Test.swift"
nice -n 15 swiftc -parse-as-library -swift-version 5 -F "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" "$work/Test.swift" -o "$work/test"
"$work/test" "$only"
