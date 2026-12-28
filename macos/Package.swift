// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Tether",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TetherCore"),
        .executableTarget(name: "Tether", dependencies: ["TetherCore"]),
        .executableTarget(name: "tether-check", dependencies: ["TetherCore"]),
    ]
)
