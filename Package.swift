// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CodexQuotaMonitor",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(
            name: "CodexQuotaMonitor",
            targets: ["CodexQuotaMonitor"]
        ),
    ],
    targets: [
        .target(name: "QuotaCore"),
        .target(
            name: "QuotaInfrastructure",
            dependencies: ["QuotaCore"],
            resources: [.process("Resources")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "ProviderCodex",
            dependencies: ["QuotaCore", "QuotaInfrastructure"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "ProviderAntigravity", dependencies: ["QuotaCore", "QuotaInfrastructure"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "ProviderClaude", dependencies: ["QuotaCore", "QuotaInfrastructure"]),
        .target(name: "QuotaFeatures", dependencies: ["QuotaCore"]),
        .target(name: "QuotaUI", dependencies: ["QuotaCore", "QuotaFeatures"], resources: [.process("Resources")]),
        .executableTarget(
            name: "CodexQuotaMonitor",
            dependencies: ["QuotaCore", "QuotaInfrastructure", "ProviderCodex", "ProviderClaude", "ProviderAntigravity", "QuotaFeatures", "QuotaUI"],
            path: "Sources/CodexQuotaMonitorApp"
        ),
        .testTarget(
            name: "CodexQuotaMonitorTests",
            dependencies: ["QuotaCore", "QuotaInfrastructure", "ProviderCodex", "ProviderClaude", "ProviderAntigravity", "QuotaFeatures", "QuotaUI"],
            path: "Tests/CodexQuotaMonitorTests",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
