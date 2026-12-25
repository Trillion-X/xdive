// swift-tools-version: 6.0
// The board for Swift programs. The work is done by the Rust library in ../rust, which the app carries in its Frameworks.
import PackageDescription

let package = Package(
    name: "ShareLiveData",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "ShareLiveData", targets: ["ShareLiveData"])],
    targets: [
        .target(name: "CShareLiveData"),
        .target(name: "ShareLiveData", dependencies: ["CShareLiveData"]),
        .testTarget(name: "ShareLiveDataTests", dependencies: ["ShareLiveData"]),
    ]
)
