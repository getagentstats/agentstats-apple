// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "agentstats-apple",
    platforms: [.iOS(.v15), .macOS(.v12), .macCatalyst(.v15), .watchOS(.v8), .tvOS(.v15), .visionOS(.v1)],
    products: [
        .library(name: "AgentStatsApp", targets: ["AgentStatsApp"]),
    ],
    targets: [
        .target(
            name: "AgentStatsApp",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .executableTarget(name: "AgentStatsAppExample", dependencies: ["AgentStatsApp"]),
        .testTarget(name: "AgentStatsAppTests", dependencies: ["AgentStatsApp"]),
    ]
)
