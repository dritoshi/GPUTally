// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "GPUTally",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "GPUTallyCore"),
        .executableTarget(name: "GPUTally", dependencies: ["GPUTallyCore"]),
        .testTarget(name: "GPUTallyCoreTests", dependencies: ["GPUTallyCore"]),
    ]
)
