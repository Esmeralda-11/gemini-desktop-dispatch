// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "gemini-desktop-dispatch",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "GDDCore",
            targets: ["GDDCore"]
        ),
        .executable(
            name: "gdd",
            targets: ["gdd"]
        ),
    ],
    targets: [
        .target(
            name: "CVirtualDisplayBridge"
        ),
        .target(
            name: "GDDCore"
        ),
        .target(
            name: "GeminiAX",
            dependencies: ["GDDCore", "CVirtualDisplayBridge"]
        ),
        .executableTarget(
            name: "gdd",
            dependencies: ["GDDCore", "GeminiAX"]
        ),
        .testTarget(
            name: "GDDCoreTests",
            dependencies: ["GDDCore"]
        ),
        .testTarget(
            name: "GeminiAXTests",
            dependencies: ["GeminiAX", "GDDCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
