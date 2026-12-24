// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Y24", platforms: [.macOS(.v15)],
    targets: [
        .target(name: "Y24Kit"),
        .executableTarget(name: "Y24App", dependencies: ["Y24Kit"]),
        .testTarget(name: "Y24KitTests", dependencies: ["Y24Kit"]),
    ])
