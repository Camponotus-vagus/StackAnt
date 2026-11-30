// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "StackAntKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "StackAntKit", targets: ["StackAntCore", "StackAntLogic", "StackAntEngine", "StackAntIO", "StackAntPipeline"]),
        .executable(name: "stackant-cli", targets: ["stackant-cli"]),
    ],
    targets: [
        .target(name: "StackAntCore"),
        .target(name: "StackAntLogic", dependencies: ["StackAntCore"]),
        .target(name: "StackAntEngine", dependencies: ["StackAntCore"]),
        .target(name: "StackAntIO", dependencies: ["StackAntCore"]),
        .target(name: "StackAntPipeline", dependencies: ["StackAntCore", "StackAntLogic", "StackAntEngine", "StackAntIO"]),
        .executableTarget(name: "stackant-cli", dependencies: ["StackAntPipeline"]),
        .testTarget(name: "StackAntLogicTests", dependencies: ["StackAntLogic"]),
        .testTarget(name: "StackAntEngineTests", dependencies: ["StackAntEngine"]),
        .testTarget(name: "StackAntIOTests", dependencies: ["StackAntIO"]),
        .testTarget(name: "StackAntPipelineTests", dependencies: ["StackAntPipeline", "StackAntCore", "StackAntEngine", "StackAntIO", "StackAntLogic"]),
    ],
    swiftLanguageModes: [.v6]
)
