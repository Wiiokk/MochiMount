// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MochiMount",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MochiMount", targets: ["KCloudPlus"])],
    targets: [
        .executableTarget(name: "KCloudPlus"),
        .testTarget(name: "KCloudPlusTests", dependencies: ["KCloudPlus"])
    ]
)
