// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "OpenMacQwenWorker",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "openmac-qwen-worker", targets: ["OpenMacQwenWorker"])],
    dependencies: [
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", exact: "0.1.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.31.3"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.31.3"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.1.6"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "0.8.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.7.1")
    ],
    targets: [.executableTarget(name: "OpenMacQwenWorker", dependencies: [
        .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
        .product(name: "MLXAudioSTT", package: "mlx-audio-swift")
    ])]
)
