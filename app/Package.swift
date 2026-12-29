// swift-tools-version: 6.0
// xdive macOS client. Builds with Command Line Tools only (no Xcode):
//   swift build && swift test
import Foundation
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

// With Command Line Tools only, swift-testing's Testing.framework lives outside
// the default search path. Add it only when xcode-select points at Command Line
// Tools and the framework is present (no-op under full Xcode).
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
func selectedDeveloperDir() -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    task.arguments = ["-p"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
    } catch {
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0, let path = String(data: data, encoding: .utf8) else { return nil }
    return URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
}
let cltDeveloperDir = URL(fileURLWithPath: "/Library/Developer/CommandLineTools").resolvingSymlinksInPath().path
let hasCLTTesting = selectedDeveloperDir() == cltDeveloperDir
    && FileManager.default.fileExists(atPath: cltFrameworks + "/Testing.framework")
// The CLT copy of _Testing_Foundation ships without a module, so the
// Testing+Foundation cross-import overlay is turned off.
let testSwift: [SwiftSetting] = v5 + (hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xfrontend", "-disable-cross-import-overlays"])] : [])
let testLink: [LinkerSetting] = hasCLTTesting ? [.unsafeFlags(["-F", cltFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltFrameworks])] : []

// Two iPhone-only libraries that are too big for git. Without them the Mac app builds and tests as usual.
let hasPhoneLibraries = ["DeviceHubFFIPkg/DeviceHubFFI.xcframework", "LlamaVisionPkg/llama.xcframework"].allSatisfy {
    FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + $0)
}
let phonePackages: [Package.Dependency] = hasPhoneLibraries ? [
    // MIT Rust DeviceHub FFI static XCFramework for zero-overlay iOS on-device control over CellUseTunnel.
    .package(name: "DeviceHubFFIPkg", path: "DeviceHubFFIPkg"),
    // On-device Metal multimodal vision runtime (llama.cpp + libmtmd) for zero-API-key local iPhone models.
    .package(name: "LlamaVisionPkg", path: "LlamaVisionPkg"),
] : []
let phoneLibraries: [Target.Dependency] = hasPhoneLibraries ? [
    .product(name: "DeviceHubFFI", package: "DeviceHubFFIPkg", condition: .when(platforms: [.iOS])),
    .product(name: "LlamaVisionBridge", package: "LlamaVisionPkg", condition: .when(platforms: [.iOS])),
] : []

let package = Package(
    name: "xdive",
    platforms: [.macOS(.v14), .iOS(.v18), .watchOS(.v11)],
    products: [
        .library(name: "XdiveCore", targets: ["XdiveCore"]),
        .library(name: "XdiveClient", targets: ["XdiveClient"]),
        .library(name: "XdiveRoomKit", targets: ["XdiveRoomKit"]),
        .executable(name: "XdiveApp", targets: ["XdiveApp"]),
        .executable(name: "xdive-client", targets: ["xdive-client"]),
        .executable(name: "FixtureApp", targets: ["FixtureApp"]),
    ],
    dependencies: [
        // The generic change gate of the capture-the-screen tool (tools/capture-the-screen/do-work/swift).
        .package(name: "CaptureTheScreen", path: "../tools/capture-the-screen/do-work/swift"),
        // The single shared OBS-safe AVCaptureSession camera bus (tools/act-on-what-any-device-sees/do-work/act-on-what-any-device-sees-swift).
        .package(name: "SharedCameraBus", path: "../tools/act-on-what-any-device-sees/do-work/act-on-what-any-device-sees-swift"),
        // Canonical shared macOS menu-bar popover chrome, lossless dictation, and delivery receipts (synced from tool-registry tools/screen-look/do-work/swift; unique dir name avoids SwiftPM 6 identity clash with capture-the-screen/do-work/swift).
        .package(name: "ScreenLookMacChrome", path: "../tools/screen-look/do-work/screen-look-swift"),
        // The Mac stage of play-moments: moments over the desktop.
        .package(name: "MomentStage", path: "../tools/play-moments/do-work/moment-stage-swift"),
        // The screen in memory that other programs look at (tools/share-live-data-between-programs). macOS only.
        .package(name: "ShareLiveData", path: "../tools/share-live-data-between-programs/do-work/share-live-data-swift"),
        // Google's WebRTC for the Mac app's live video to each person in a room. Pinned; macOS only.
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "159.0.0"),
    ] + phonePackages,
    targets: [
        // Pure Foundation + LocalAuthentication biometric gate: protocol, parser, mapping, event planning, kill switch.
        .target(
            name: "XdiveCore",
            swiftSettings: v5,
            linkerSettings: [.linkedFramework("LocalAuthentication")]
        ),
        // macOS frameworks: capture, audio, executor, input tap, overlay, session.
        .target(
            name: "XdiveClient",
            dependencies: [
                "XdiveCore",
                "XdiveRoomKit",
                .product(name: "CaptureTheScreen", package: "CaptureTheScreen"),
                .product(name: "SharedCameraBus", package: "SharedCameraBus"),
                .product(name: "ScreenLookMacChrome", package: "ScreenLookMacChrome"),
                .product(name: "TrillionScreens", package: "ScreenLookMacChrome"),
                .product(name: "ShareLiveData", package: "ShareLiveData", condition: .when(platforms: [.macOS])),
                .product(name: "WebRTC", package: "WebRTC", condition: .when(platforms: [.macOS])),
            ],
            resources: [.process("Resources"), .copy("AvatarPacks"), .copy("mac-look"), .copy("mac-look-app"), .copy("mac-look-stage")],
            swiftSettings: v5,
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit"),
                .linkedFramework("CoreMotion"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreImage"),
            ]
        ),
        .target(
            name: "XdiveRoomKit",
            dependencies: phoneLibraries,
            path: "Sources/XdiveRoomKit",
            // The three cursors with a face, on one sheet.
            resources: [.copy("Resources/faces"), .copy("Resources/xdive-mark.png"), .copy("Resources/shelf.json")],
            swiftSettings: v5
        ),
        .executableTarget(
            name: "XdiveApp",
            dependencies: [
                "XdiveCore",
                "XdiveClient",
                "XdiveRoomKit",
                .product(name: "ScreenLookMacChrome", package: "ScreenLookMacChrome"),
                .product(name: "TrillionScreens", package: "ScreenLookMacChrome"),
                .product(name: "MomentMaker", package: "ScreenLookMacChrome"),
                .product(name: "MomentStage", package: "MomentStage"),
            ],
            // The screen list stays at the project root, and the app ships that same file.
            resources: [.copy("Resources/HoloFoil.metal"), .copy("Resources/ShowLight.metal"), .copy("Resources/show-score.m4a"), .copy("Resources/show-waits.m4a"), .copy("Resources/show-comes.m4a"),
                        .copy("Resources/show-under.m4a"), .copy("Resources/show-bells.m4a"), .copy("Resources/show-ready.m4a"), .copy("Resources/show-dinner.webp"), .copy("Resources/show-jen.webp"), .copy("Resources/show-alec.webp"),
                        .copy("Resources/living-cursors"),
                        .copy("Resources/CalSans.ttf"), .copy("Resources/CalSans-OFL.txt"), .copy("Resources/notification-kinds.json"), .copy("Resources/notice-symbols.json"), .copy("Resources/House"), .copy("../../../screens-in-this-project.json")],
            swiftSettings: v5,
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("Security"), .linkedFramework("Metal"), .linkedFramework("WebKit")]
        ),
        .executableTarget(name: "xdive-client", dependencies: ["XdiveCore", "XdiveClient"], swiftSettings: v5),
        .executableTarget(name: "FixtureApp", swiftSettings: v5),
        .testTarget(
            name: "XdiveRoomKitTests",
            dependencies: ["XdiveRoomKit"],
            path: "Tests/XdiveRoomKitTests",
            swiftSettings: testSwift,
            linkerSettings: testLink
        ),
        .testTarget(
            name: "XdiveAppTests",
            dependencies: [
                "XdiveApp",
                .product(name: "ScreenLookMacChrome", package: "ScreenLookMacChrome"),
                .product(name: "TrillionScreens", package: "ScreenLookMacChrome"),
                .product(name: "MomentMaker", package: "ScreenLookMacChrome"),
                .product(name: "MomentStage", package: "MomentStage"),
            ],
            swiftSettings: testSwift,
            linkerSettings: testLink
        ),
        .testTarget(name: "XdiveCoreTests", dependencies: ["XdiveCore"], swiftSettings: testSwift, linkerSettings: testLink),
        .testTarget(
            name: "XdiveClientTests",
            dependencies: [
                "XdiveCore",
                "XdiveClient",
                "XdiveRoomKit",
                .product(name: "CaptureTheScreen", package: "CaptureTheScreen"),
                .product(name: "SharedCameraBus", package: "SharedCameraBus"),
                .product(name: "ScreenLookMacChrome", package: "ScreenLookMacChrome"),
                .product(name: "ShareLiveData", package: "ShareLiveData"),
            ],
            swiftSettings: testSwift, linkerSettings: testLink),
    ]
)
