// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SkySteer",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SkySteerCore", targets: ["SkySteerCore"]),
        .library(name: "MacDesktop", targets: ["MacDesktop"]),
        .library(name: "Providers", targets: ["Providers"]),
        .library(name: "LiveBrain", targets: ["LiveBrain"]),
        .executable(name: "SkySteerApp", targets: ["SkySteerApp"]),
    ],
    targets: [
        .target(name: "SkySteerCore"),
        .target(name: "MacDesktop", dependencies: ["SkySteerCore"]),
        .target(name: "Providers", dependencies: ["SkySteerCore"]),
        .target(name: "LiveBrain", dependencies: ["SkySteerCore", "Providers"]),
        .executableTarget(name: "SkySteerApp", dependencies: ["SkySteerCore", "MacDesktop", "Providers", "LiveBrain"]),
        .executableTarget(name: "VoiceTimingProbe", dependencies: ["Providers", "LiveBrain", "SkySteerCore"], path: "Tools/VoiceTimingProbe"),
        .testTarget(name: "CoreTests", dependencies: ["SkySteerCore"]),
        .testTarget(name: "MacTests", dependencies: ["MacDesktop", "SkySteerCore"]),
        .testTarget(name: "ProviderTests", dependencies: ["Providers", "SkySteerCore", "VoiceTimingProbe"]),
        .testTarget(name: "LiveBrainTests", dependencies: ["LiveBrain", "Providers", "SkySteerCore"]),
        .testTarget(name: "AppTests", dependencies: ["SkySteerApp", "SkySteerCore"]),
    ]
)
