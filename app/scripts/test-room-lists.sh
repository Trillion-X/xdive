#!/bin/sh
# Standalone check for RoomOfferLedger, RoomKeyedQueues, and RoomCursorLane (no app build needed).
set -eu
cd "$(dirname "$0")/.."
ref=${1:-WORKTREE}
mkdir -p .build
work=$(mktemp -d .build/room-lists.XXXXXX)
trap 'rm -rf "$work"' EXIT

if [ "$ref" = "WORKTREE" ]; then
  cp Sources/XdiveClient/RoomKeyedQueues.swift "$work/RoomKeyedQueues.swift"
  cp Sources/XdiveClient/RoomCursorLane.swift "$work/RoomCursorLane.swift"
  awk '/^struct RoomOfferLedger \{/,/^\/\/ MARK: - Rules/' Sources/XdiveClient/RoomVideoSender.swift \
    | sed '$d' > "$work/RoomOfferLedger.swift"
else
  git show "$ref:app/Sources/XdiveClient/RoomKeyedQueues.swift" > "$work/RoomKeyedQueues.swift"
  git show "$ref:app/Sources/XdiveClient/RoomCursorLane.swift" > "$work/RoomCursorLane.swift"
  git show "$ref:app/Sources/XdiveClient/RoomVideoSender.swift" \
    | awk '/^struct RoomOfferLedger \{/,/^\/\/ MARK: - Rules/' \
    | sed '$d' > "$work/RoomOfferLedger.swift"
fi

cat "$work/RoomKeyedQueues.swift" > "$work/All.swift"
echo "" >> "$work/All.swift"
tail -n +2 "$work/RoomCursorLane.swift" >> "$work/All.swift"
echo "" >> "$work/All.swift"
cat "$work/RoomOfferLedger.swift" >> "$work/All.swift"
echo "" >> "$work/All.swift"
cat scripts/test-room-lists.swift >> "$work/All.swift"

nice -n 15 swiftc -parse-as-library -swift-version 5 "$work/All.swift" -o "$work/test"
"$work/test"
