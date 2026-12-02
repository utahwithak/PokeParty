// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PokePartyCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DeviceControl", targets: ["DeviceControl"]),
        .library(name: "BattleCore", targets: ["BattleCore"]),
        // Compatibility for CLI scripts that still compile app-specific code with swiftc.
        .library(name: "BattleCoreStatic", type: .static, targets: ["BattleCore"]),
        .library(name: "BattleObservation", targets: ["BattleObservation"]),
        .library(name: "BattleObservationStatic", type: .static, targets: ["BattleObservation"]),
        .library(name: "BattleTracking", targets: ["BattleTracking"]),
        .library(name: "BattleTrackingStatic", type: .static, targets: ["BattleTracking"]),
        .executable(name: "device-probe", targets: ["DeviceProbe"]),
        .executable(name: "battle-bench", targets: ["BattleBench"])
    ],
    targets: [
        .target(name: "BattleCore", resources: [.process("Resources")]),
        .target(name: "BattleObservation"),
        .executableTarget(name: "DeviceProbe", dependencies: ["DeviceControl"], path: "device-probe"),
        .target(name: "DeviceControl", resources: [.copy("Resources/scrcpy-server"), .copy("Resources/scrcpy-LICENSE")]),
        .testTarget(name: "DeviceControlTests", dependencies: ["DeviceControl"], resources: [.copy("Fixtures")]),
        .target(name: "BattleTracking", dependencies: ["BattleCore", "BattleObservation"]),
        .executableTarget(
            name: "BattleBench", dependencies: ["BattleCore"], path: "bench",
            exclude: ["data"], sources: ["main.swift"]
        ),
        .testTarget(name: "BattleCoreTests", dependencies: ["BattleCore"]),
        .testTarget(name: "BattleObservationTests", dependencies: ["BattleObservation"]),
        .testTarget(
            name: "BattleTrackingTests", dependencies: ["BattleTracking", "BattleObservation"],
            resources: [.process("Fixtures")]
        )
    ],
    swiftLanguageModes: [.v6]
)
