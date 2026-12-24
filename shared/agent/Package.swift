// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentPrompts",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "AgentPrompts", targets: ["AgentPrompts"])],
    targets: [
        .target(
            name: "AgentPrompts", path: ".", exclude: ["tools/windows"],
            resources: [.copy("prompts"), .copy("tools/common"), .copy("tools/ios")]
        )
    ]
)
