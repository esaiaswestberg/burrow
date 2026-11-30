// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Burrow",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Burrow", targets: ["Burrow"]),
        .library(name: "BurrowCore", targets: ["BurrowCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
        // Local HTTPS certificates. swift-crypto stays on 4.x: 5.x needs Swift 6.2, CI has 6.1.
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", "4.5.2"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.4"),
    ],
    targets: [
        // UI-free logic: models, config, SSH engine, collision detection.
        .target(name: "BurrowCore", dependencies: [
            "Yams", "AskpassShared",
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "SwiftASN1", package: "swift-asn1"),
        ]),
        // The menu bar app. Assembled into Burrow.app by scripts/bundle.sh.
        .executableTarget(name: "Burrow", dependencies: [
            "BurrowCore",
            .product(name: "Sparkle", package: "Sparkle"),
        ]),
        // Message types shared by the app and the askpass helper (no dependencies).
        .target(name: "AskpassShared"),
        // ssh's SSH_ASKPASS program; forwards prompts to the app. Shipped in Contents/MacOS.
        .executableTarget(name: "burrow-askpass", dependencies: ["AskpassShared"], path: "Sources/BurrowAskpass"),
        // Depends on the helper so it gets built for the end-to-end auth tests.
        .testTarget(name: "BurrowCoreTests", dependencies: ["BurrowCore", "burrow-askpass"]),
    ]
)
