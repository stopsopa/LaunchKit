// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LaunchKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LaunchKitCore", targets: ["LaunchKitCore"]),
        .executable(name: "launchkit", targets: ["launchkit"]),
        .executable(name: "LaunchKitApp", targets: ["LaunchKitApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
    ],
    targets: [
        .target(name: "LaunchKitCore", dependencies: ["Yams"]),
        .executableTarget(
            name: "launchkit",
            dependencies: ["LaunchKitCore", .product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .executableTarget(name: "LaunchKitApp", dependencies: ["LaunchKitCore"]),
        .testTarget(name: "LaunchKitCoreTests", dependencies: ["LaunchKitCore"]),
    ]
)
