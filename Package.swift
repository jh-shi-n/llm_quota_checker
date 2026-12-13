// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CodexQuotaMonitor",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CodexQuotaMonitorKit",
            targets: ["CodexQuotaMonitorKit"]
        ),
        .executable(
            name: "CodexQuotaMonitor",
            targets: ["CodexQuotaMonitor"]
        ),
    ],
    targets: [
        .target(name: "QuotaCore"),
        .target(name: "QuotaInfrastructure", dependencies: ["QuotaCore"]),
        .target(name: "ProviderCodex", dependencies: ["QuotaCore", "QuotaInfrastructure"]),
        .target(name: "ProviderClaude", dependencies: ["QuotaCore", "QuotaInfrastructure"]),
        .target(name: "QuotaFeatures", dependencies: ["QuotaCore"]),
        .target(name: "QuotaUI", dependencies: ["QuotaCore", "QuotaFeatures"]),
        .target(
            name: "CodexQuotaMonitorKit",
            dependencies: ["QuotaCore", "QuotaInfrastructure", "ProviderCodex", "ProviderClaude", "QuotaFeatures", "QuotaUI"],
            path: "Sources/CodexQuotaMonitorKit",
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "CodexQuotaMonitor",
            dependencies: ["CodexQuotaMonitorKit", "QuotaFeatures", "ProviderCodex"],
            path: "Sources/CodexQuotaMonitorApp"
        ),
        .testTarget(
            name: "CodexQuotaMonitorTests",
            dependencies: ["CodexQuotaMonitorKit", "QuotaFeatures", "ProviderCodex"],
            path: "Tests/CodexQuotaMonitorTests",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
