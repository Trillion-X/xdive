// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeviceHubFFIPkg",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "DeviceHubFFI", targets: ["DeviceHubFFI"]),
    ],
    targets: [
        .binaryTarget(
            name: "DeviceHubFFI",
            path: "DeviceHubFFI.xcframework"
        ),
    ]
)
