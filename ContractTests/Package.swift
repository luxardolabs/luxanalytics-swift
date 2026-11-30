// swift-tools-version: 6.0
// The headless decode suite for the SDK's wire models (luxios decode stage, CONTRACT_TESTS).
// The `Contracts` target compiles the REAL model file through a symlink (no copy, no drift):
// AnalyticsEvent.swift is Foundation-only, so it builds on the macOS host and `swift test`
// runs with no simulator. Touches nothing in the LuxAnalytics package.
import PackageDescription

let package = Package(
    name: "Contracts",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "Contracts"),
        .testTarget(name: "ContractsTests", dependencies: ["Contracts"]),
    ]
)
