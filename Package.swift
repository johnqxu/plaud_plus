// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PlaudPlus",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LinkModel"),
        .executableTarget(name: "PinLink", dependencies: ["LinkModel"]),
        .testTarget(name: "LinkModelTests", dependencies: ["LinkModel"])
    ]
)
