// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "xdive_parakeet_ane",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "xdive_parakeet_ane",
            type: .dynamic,
            targets: ["XdiveParakeetAne"]
        ),
        .executable(
            name: "parakeet-ane-bench",
            targets: ["ParakeetAneBench"]
        ),
    ],
    targets: [
        .target(
            name: "XdiveParakeetAne",
            path: "Sources/XdiveParakeetAne",
            linkerSettings: [
                .linkedFramework("CoreML"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "ParakeetAneBench",
            dependencies: ["XdiveParakeetAne"],
            path: "Sources/ParakeetAneBench",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Foundation"),
            ]
        ),
    ]
)
