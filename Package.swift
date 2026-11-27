// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PokePartyCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "BattleCore", targets: ["BattleCore"]),
        // Compatibility for CLI scripts that still compile app-specific code with swiftc.
        .library(name: "BattleCoreStatic", type: .static, targets: ["BattleCore"]),
        .library(name: "BattleObservation", targets: ["BattleObservation"]),
        .library(name: "BattleObservationStatic", type: .static, targets: ["BattleObservation"]),
        .library(name: "BattleTracking", targets: ["BattleTracking"]),
        .library(name: "BattleTrackingStatic", type: .static, targets: ["BattleTracking"]),
        .executable(name: "battle-bench", targets: ["BattleBench"])
    ],
    targets: [
        .target(name: "BattleCore", resources: [.process("Resources")]),
        .target(name: "BattleObservation"),
        .target(name: "BattleTracking", dependencies: ["BattleCore", "BattleObservation"]),
        .executableTarget(
            name: "BattleBench", dependencies: ["BattleCore"], path: "bench",
            exclude: ["data"], sources: ["main.swift"],
            // Preserve the existing benchmark's Swift 5 concurrency behavior.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "BattleCoreTests", dependencies: ["BattleCore"]),
        .testTarget(name: "BattleObservationTests", dependencies: ["BattleObservation"]),
        .testTarget(name: "BattleTrackingTests", dependencies: ["BattleTracking", "BattleObservation"])
    ]
)
