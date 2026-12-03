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
            name: "GDDCore"
        ),
        .executableTarget(
            name: "gdd",
            dependencies: ["GDDCore"]
        ),
        .testTarget(
            name: "GDDCoreTests",
            dependencies: ["GDDCore"]
        ),
    ]
)
