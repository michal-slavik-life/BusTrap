// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BusTap",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "BusTap", path: "Sources/BusTap"),
        .testTarget(name: "BusTapTests", dependencies: ["BusTap"], path: "Tests/BusTapTests"),
    ]
)
