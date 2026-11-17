// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TrueSweep",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TrueSweep", targets: ["TrueSweep"]),
        .executable(name: "tsweep", targets: ["tsweep"]),
    ],
    targets: [
        .target(name: "SweepCore"),
        .executableTarget(name: "TrueSweep", dependencies: ["SweepCore"]),
        .executableTarget(name: "tsweep", dependencies: ["SweepCore"]),
        .testTarget(name: "SweepCoreTests", dependencies: ["SweepCore"]),
    ]
)
