// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KillSwitchPrototype",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "KillSwitchCore", targets: ["KillSwitchCore"])
    ],
    targets: [
        .target(name: "KillSwitchCore"),
        .testTarget(name: "KillSwitchCoreTests", dependencies: ["KillSwitchCore"])
    ]
)
