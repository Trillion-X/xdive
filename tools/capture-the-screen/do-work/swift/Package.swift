// swift-tools-version: 6.0
// Screen frame change detection and the shared ScreenCaptureKit session for room audio.
import PackageDescription

let package = Package(
    name: "CaptureTheScreen",
    platforms: [.macOS(.v14)],
    products: [.library(name: "CaptureTheScreen", targets: ["CaptureTheScreen"])],
    targets: [
        .target(name: "CaptureTheScreen", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
