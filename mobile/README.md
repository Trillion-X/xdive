# xdive Mobile (iOS + watchOS)

Standalone open-source (`MITNC-1.0`) iPhone, iPad, and Apple Watch shell for **xdive**, the live multiplayer screen, voice, and spatial-layer room for friends and AIs on any device.

All room transport, zero-knowledge `#t=&k=` fragment links, peer presence, spatial ink, cursor handoff, metallic X orb, and watchOS deck logic live in one shared SwiftPM package: [`../app/Sources/XdiveRoomKit`](../app/Sources/XdiveRoomKit). This folder holds only the thin native app shells, entitlements, icon assets, and App Store review notes.

## Architecture

- Zero external vendor, database, or proprietary account dependencies.
- Zero duplicated room UI code: both targets depend on the local `XdiveRoomKit` package at `../app`.
- App Store-safe public APIs only (no private APIs, no `NEPacketTunnelProvider`, no XCUITest runners).
- Universal links (`applinks:join.goxdive.com`) and custom scheme (`xdive://room/<id>#t=<tok>&k=<key>`) keep secrets strictly inside the URL fragment.
- Apple Watch pairs directly via a scoped 6-character code or `WCSession` handoff from iPhone, with no external account login required.

## Contents

- `project.yml`: XcodeGen specification for `Xdive` (iOS 18.0+, `com.goxdive.ios`) and embedded `XdiveWatch` (watchOS 11.0+, `com.goxdive.ios.watchkitapp`).
- `iOS/XdiveMobileApp.swift`: Thin iOS entry point mounting `LiveRoomStageView` and handling incoming `#t=&k=` room links.
- `iOS/Xdive.entitlements`: Associated domains (`applinks:join.goxdive.com`).
- `Watch/XdiveWatchApp.swift`: Thin watchOS entry point mounting `WatchRoomDeckView`, `WatchRoomTokenVault`, and `WCSession` token handoff.
- `Shared/Assets.xcassets`: Universal 1024x1024 iOS and watchOS `AppIcon` derived from the xdive 3D metallic mark.
- `AppStore/review-notes.txt`: Zero-credential App Store Review Guideline 2.1 notes using `https://join.goxdive.com`.

## Source-Build Prerequisites

- macOS 14+ with Xcode 16+ (or newer) and iOS 18+ / watchOS 11+ simulator runtimes.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

## Generate & Build

From the repo root (or anywhere on disk using absolute paths):

```bash
xcodegen generate \
  --spec /Users/brianakhtar/dev/xdive/mobile/project.yml \
  --project /Users/brianakhtar/dev/xdive/mobile

xcodebuild \
  -project /Users/brianakhtar/dev/xdive/mobile/XdiveMobile.xcodeproj \
  -scheme Xdive \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  build

xcodebuild \
  -project /Users/brianakhtar/dev/xdive/mobile/XdiveMobile.xcodeproj \
  -scheme XdiveWatch \
  -destination 'generic/platform=watchOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

## Demo Launch Arguments (Simulators)

- iOS (`Xdive`): pass `-xdive-room-demo` to launch directly into the interactive room stage preview.
- watchOS (`XdiveWatch`): pass `-xdive-watch-demo` to launch directly into the vertical page watch deck preview.

```bash
xcrun simctl launch <IOS_SIM_UDID> com.goxdive.ios -xdive-room-demo
xcrun simctl launch <WATCH_SIM_UDID> com.goxdive.ios.watchkitapp -xdive-watch-demo
```

## Joining a Live Room From Any Device

Friends and collaborators can join the same encrypted room from iPhone, Android, Windows, Mac, Linux, or any web browser at `https://join.goxdive.com` with nothing to install. Local data stays on your device, and leaving or revoking a room ends access immediately.

## License

`MITNC-1.0` (free, open-source non-commercial; see [`../LICENSE`](../LICENSE)).
