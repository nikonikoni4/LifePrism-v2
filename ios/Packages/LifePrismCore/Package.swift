// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LifePrismCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "LifePrismCore",
            targets: [
                "LifePrismShared",
                "LifePrismInfra",
                "SyncContext",
                "DiaryContext",
                "MediaContext",
                "MoodContext",
                "ValuesContext",
                "RecordsContext",
                "ActivityContext",
                "TimeBlocksContext",
                "HabitsContext",
                "ChatContext",
                "ReportContext",
                "LifePrismAdapters",
                "LifePrismBootstrap",
            ]
        ),
        .library(name: "LifePrismBootstrap", targets: ["LifePrismBootstrap"]),
        .library(name: "LifePrismShared", targets: ["LifePrismShared"]),
    ],
    dependencies: [
        .package(path: "../../../shared/agent"),
    ],
    targets: [
        // MARK: - Core Shared Kernel (zero internal dependencies)
        .target(
            name: "LifePrismShared",
            dependencies: []
        ),

        // MARK: - Local Persistence & Storage Infrastructure
        .target(
            name: "LifePrismInfra",
            dependencies: ["LifePrismShared"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // MARK: - Sync Bounded Context (OCP: zero business context imports)
        .target(
            name: "SyncContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),

        // MARK: - Business Bounded Contexts (strictly mutually isolated)
        .target(
            name: "DiaryContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "MediaContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "MoodContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "ValuesContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "RecordsContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "ActivityContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "HabitsContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "TimeBlocksContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),
        .target(
            name: "ChatContext",
            dependencies: [
                "LifePrismShared", "LifePrismInfra",
                .product(name: "AgentPrompts", package: "agent"),
            ]
        ),
        .target(
            name: "ReportContext",
            dependencies: ["LifePrismShared", "LifePrismInfra"]
        ),

        // MARK: - Outbound / Platform Adapters (TLS, Bonjour, Keychain, BYOK LLM, Audio)
        .target(
            name: "LifePrismAdapters",
            dependencies: ["LifePrismShared", "LifePrismInfra", "SyncContext"]
        ),

        // MARK: - Single Composition Root
        .target(
            name: "LifePrismBootstrap",
            dependencies: [
                "LifePrismShared",
                "LifePrismInfra",
                "SyncContext",
                "DiaryContext",
                "MediaContext",
                "MoodContext",
                "ValuesContext",
                "RecordsContext",
                "ActivityContext",
                "TimeBlocksContext",
                "HabitsContext",
                "ChatContext",
                "ReportContext",
                "LifePrismAdapters",
            ]
        ),

        // MARK: - Unit, Contract, Architecture & Integration Tests
        .testTarget(
            name: "LifePrismCoreTests",
            dependencies: [
                .product(name: "AgentPrompts", package: "agent"),
                "LifePrismShared",
                "LifePrismInfra",
                "SyncContext",
                "DiaryContext",
                "MediaContext",
                "MoodContext",
                "ValuesContext",
                "RecordsContext",
                "ActivityContext",
                "TimeBlocksContext",
                "HabitsContext",
                "ChatContext",
                "ReportContext",
                "LifePrismAdapters",
                "LifePrismBootstrap",
            ]
        ),
    ]
)
