// swift-tools-version:5.10
import PackageDescription

// MuteSightKit: the detection pipeline, shared by the iOS app and the macOS replay tool.
// - MuteSightCore: pure Swift logic (text parsing, overlay detection, fusion, status dots). No Apple UI or media frameworks.
// - MuteSightVision: AVFoundation, Core Image and Vision glue (frame sources, screen locator, OCR).
// - MuteSightJudge: an on-device vision-language model (Qwen2.5-VL-3B via MLX Swift) that judges program vs ad.
//   Kept apart so MuteSightCore and MuteSightVision never depend on MLX.
// - mutesight-replay: macOS command-line tool that runs the pipeline on a recorded clip.
let package = Package(
    name: "MuteSightKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MuteSightCore", targets: ["MuteSightCore"]),
        .library(name: "MuteSightVision", targets: ["MuteSightVision"]),
        .library(name: "MuteSightJudge", targets: ["MuteSightJudge"]),
        .executable(name: "mutesight-replay", targets: ["MuteSightReplay"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0"),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface", exact: "1.0.1"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
    ],
    targets: [
        .target(name: "MuteSightCore", path: "Sources/MuteSightCore"),
        .target(name: "MuteSightVision", dependencies: ["MuteSightCore"], path: "Sources/MuteSightVision"),
        .target(
            name: "MuteSightJudge",
            dependencies: [
                "MuteSightCore",
                "MuteSightVision",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            path: "Sources/MuteSightJudge"
        ),
        .executableTarget(
            name: "MuteSightReplay",
            dependencies: ["MuteSightCore", "MuteSightVision", "MuteSightJudge"],
            path: "Sources/MuteSightReplay"
        ),
        .testTarget(name: "MuteSightCoreTests", dependencies: ["MuteSightCore"], path: "Tests/MuteSightCoreTests"),
        .testTarget(name: "MuteSightVisionTests", dependencies: ["MuteSightVision"], path: "Tests/MuteSightVisionTests"),
    ]
)
