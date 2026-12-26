// swift-tools-version: 6.0
// SPDX-License-Identifier: MPL-2.0
import PackageDescription

let package = Package(
    name: "PlaudPlus",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LinkModel"),
        .executableTarget(name: "PinLink", dependencies: ["LinkModel"]),
        .testTarget(name: "PinLinkTests", dependencies: ["PinLink", "LinkModel"]),
        .testTarget(name: "LinkModelTests", dependencies: ["LinkModel"])
    ]
)
