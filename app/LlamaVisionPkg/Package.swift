// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LlamaVisionPkg",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "LlamaVisionBridge", targets: ["LlamaVisionBridge"]),
    ],
    targets: [
        .binaryTarget(
            name: "LlamaXCFramework",
            path: "llama.xcframework"
        ),
        .target(
            name: "LlamaVisionBridge",
            dependencies: ["LlamaXCFramework"],
            path: "Sources/LlamaVisionBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Foundation"),
                .linkedLibrary("c++"),
            ]
        ),
    ]
)
