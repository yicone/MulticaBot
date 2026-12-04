// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MulticaCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "MulticaCore",
            targets: ["MulticaCore"]
        ),
    ],
    targets: [
        .target(
            name: "MulticaCore",
            path: ".",
            exclude: [
                "Tests",
            ],
            sources: [
                "Models",
                "Networking",
                "Store",
                "Utils",
            ]
        ),
        .testTarget(
            name: "MulticaCoreTests",
            dependencies: ["MulticaCore"],
            path: "Tests/MulticaCoreTests"
        ),
    ]
)
