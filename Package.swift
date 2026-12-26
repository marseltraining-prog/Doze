// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Doze",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "Core", targets: ["Core"]),
        .executable(name: "Doze", targets: ["Doze"]),
    ],
    targets: [
        .target(name: "Core"),
        .executableTarget(name: "Doze", dependencies: ["Core"]),
        .testTarget(name: "CoreTests", dependencies: ["Core", "Doze"]),
    ]
)
