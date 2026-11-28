// swift-tools-version:5.10
import PackageDescription

// MuteSightKit: the detection pipeline, shared by the iOS app and the macOS replay tool.
// - MuteSightCore: pure Swift logic (text parsing, overlay detection, fusion, status dots). No Apple UI or media frameworks.
// - MuteSightVision: AVFoundation, Core Image and Vision glue (frame sources, screen locator, OCR).
// - mutesight-replay: macOS command-line tool that runs the pipeline on a recorded clip.
let package = Package(
    name: "MuteSightKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MuteSightCore", targets: ["MuteSightCore"]),
        .library(name: "MuteSightVision", targets: ["MuteSightVision"]),
        .executable(name: "mutesight-replay", targets: ["MuteSightReplay"]),
    ],
    targets: [
        .target(name: "MuteSightCore", path: "Sources/MuteSightCore"),
        .target(name: "MuteSightVision", dependencies: ["MuteSightCore"], path: "Sources/MuteSightVision"),
        .executableTarget(
            name: "MuteSightReplay",
            dependencies: ["MuteSightCore", "MuteSightVision"],
            path: "Sources/MuteSightReplay"
        ),
        .testTarget(name: "MuteSightCoreTests", dependencies: ["MuteSightCore"], path: "Tests/MuteSightCoreTests"),
    ]
)
