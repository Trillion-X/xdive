// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CopySetupPromptApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CopySetupPromptApp", targets: ["CopySetupPromptApp"]),
    ],
    targets: [
        .executableTarget(
            name: "CopySetupPromptApp",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("AppKit")]
        ),
    ]
)
