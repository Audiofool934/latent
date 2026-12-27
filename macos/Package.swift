// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Latent",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Latent", targets: ["LatentApp"]),
        .executable(name: "LatentBenchmark", targets: ["LatentBenchmark"]),
        .executable(name: "LatentDevelopBenchmark", targets: ["LatentDevelopBenchmark"]),
    ],
    targets: [
        .target(name: "LatentCore"),
        .target(name: "LatentDevelop"),
        .executableTarget(name: "LatentApp", dependencies: ["LatentCore", "LatentDevelop"]),
        .executableTarget(name: "LatentBenchmark", dependencies: ["LatentCore"], path: "Tools/LatentBenchmark"),
        .executableTarget(name: "LatentDevelopBenchmark", dependencies: ["LatentDevelop"], path: "Tools/DevelopBenchmark"),
        .testTarget(name: "LatentCoreTests", dependencies: ["LatentCore"]),
        .target(name: "SampleRAW", path: "Tests/SampleRAW"),
        .testTarget(name: "LatentDevelopTests", dependencies: ["LatentDevelop", "SampleRAW"]),
        .testTarget(name: "LatentAppTests", dependencies: ["LatentApp", "LatentCore", "LatentDevelop", "SampleRAW"]),
    ]
)
