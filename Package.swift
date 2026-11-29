// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Burrow",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Burrow", targets: ["Burrow"]),
        .library(name: "BurrowCore", targets: ["BurrowCore"]),
    ],
    targets: [
        // UI-free logic: models, config, SSH engine, collision detection.
        .target(name: "BurrowCore"),
        // The menu bar app. Assembled into Burrow.app by scripts/bundle.sh.
        .executableTarget(name: "Burrow", dependencies: ["BurrowCore"]),
        .testTarget(name: "BurrowCoreTests", dependencies: ["BurrowCore"]),
    ]
)
