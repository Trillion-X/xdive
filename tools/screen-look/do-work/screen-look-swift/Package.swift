// swift-tools-version: 6.0
// screen-look, Swift half: ONE canonical macOS Menu-Bar Popover Chrome, Lossless Multi-Segment
// Voice Dictation, and Honest Multi-Target Delivery Receipt package shared by xdive & stream-operator-cockpit.
// Builds with Command Line Tools only (no Xcode required): `swift build && swift test`.
import PackageDescription

let package = Package(
    name: "ScreenLookMacChrome",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MomentMaker", targets: ["MomentMaker"]),
        .library(name: "ScreenLookMacChrome", targets: ["ScreenLookMacChrome"]),
        .library(name: "TrillionScreens", targets: ["TrillionScreens"]),
    ],
    targets: [
        .target(name: "MomentMaker", dependencies: ["ScreenLookMacChrome"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(
            name: "ScreenLookMacChrome",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
            ]
        ),
        .target(
            name: "TrillionScreens",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "ScreenLookMacChromeTests",
            dependencies: ["ScreenLookMacChrome"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
