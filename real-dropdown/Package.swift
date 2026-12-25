// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "real-dropdown",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../tools/screen-look/do-work/screen-look-swift")],
    targets: [
        .executableTarget(
            name: "real-dropdown",
            dependencies: [.product(name: "ScreenLookMacChrome", package: "screen-look-swift")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
