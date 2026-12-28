// swift-tools-version: 6.0
import PackageDescription

// The voice that ships inside xdive.app (scripts/stage-voice.sh). Kokoro runs through FluidAudio (Apache-2.0).
let package = Package(
    name: "xdive-voice",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6")],
    targets: [
        .executableTarget(name: "xdive-voice", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]),
        .testTarget(name: "xdive-voiceTests", dependencies: ["xdive-voice"]),
    ]
)
