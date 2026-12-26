// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PaneDock",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "PaneDock"),
        .testTarget(name: "PaneDockTests", dependencies: ["PaneDock"], path: "Tests/PaneDockTests")
    ]
)
