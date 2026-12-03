// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WhisperFlow",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "WhisperFlow",
            targets: ["WhisperFlow"]
        ),
        .executable(
            name: "WhisperFlowApp",
            targets: ["WhisperFlowApp"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"),
    ],
    targets: [
        .target(
            name: "WhisperFlow",
            path: "Sources/WhisperFlow"
        ),
        .executableTarget(
            name: "WhisperFlowApp",
            dependencies: [
                "WhisperFlow",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/WhisperFlowApp"
        ),
        .testTarget(
            name: "WhisperFlowTests",
            dependencies: ["WhisperFlow"],
            path: "Tests/WhisperFlowTests"
        ),
    ]
)
