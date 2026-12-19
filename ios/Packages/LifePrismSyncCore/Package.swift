// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LifePrismSyncCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "LifePrismSessionFormat", targets: ["LifePrismSessionFormat"]),
        .library(
            name: "LifePrismSyncCore",
            targets: ["LifePrismSyncCore"]
        ),
    ],
    targets: [
        .target(name: "LifePrismSessionFormat"),
        .testTarget(name: "LifePrismSessionFormatTests", dependencies: ["LifePrismSessionFormat"]),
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
