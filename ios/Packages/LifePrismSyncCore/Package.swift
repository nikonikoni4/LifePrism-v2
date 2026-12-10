// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LifePrismSyncCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "LifePrismSyncCore",
            targets: ["LifePrismSyncCore"]
        ),
    ],
    targets: [
        .target(
            name: "LifePrismSyncCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .testTarget(
            name: "LifePrismSyncCoreTests",
            dependencies: ["LifePrismSyncCore"]
        ),
    ]
)
