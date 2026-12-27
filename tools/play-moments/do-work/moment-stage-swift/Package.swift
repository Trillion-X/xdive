// swift-tools-version: 6.0
// The Mac stage of play-moments: it shows the web player over the desktop and answers for the Mac.
// The folder's name is the package's identity in SwiftPM, so no other package may have one of the same name.
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "MomentStage",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MomentStage", targets: ["MomentStage"])],
    targets: [
        .target(name: "MomentStage", swiftSettings: v5, linkerSettings: [.linkedFramework("WebKit")]),
        .testTarget(name: "MomentStageTests", dependencies: ["MomentStage"], resources: [.copy("page")], swiftSettings: v5),
    ]
)
