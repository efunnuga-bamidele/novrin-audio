// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "novrin-audio",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../novrin-kit")],
    targets: [
        // Working on every sample is far too slow without the optimiser, also while trying things out
        .target(name: "AudioCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "NovrinAudio", dependencies: [
            "AudioCore", .product(name: "NovrinKit", package: "novrin-kit"), .product(name: "NovrinUI", package: "novrin-kit"),
        ]),
        .testTarget(name: "AudioCoreTests", dependencies: ["AudioCore"]),
        .testTarget(name: "NovrinAudioTests", dependencies: ["NovrinAudio"]),
    ],
    swiftLanguageModes: [.v6]
)
