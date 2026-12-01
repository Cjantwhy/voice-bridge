// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "VoiceBridgeShared",
    platforms: [
        .macOS(.v14),
        .iOS(.v16)
    ],
    products: [
        .library(
            name: "VoiceBridgeShared",
            targets: ["VoiceBridgeShared"]
        )
    ],
    targets: [
        .target(
            name: "VoiceBridgeShared"
        ),
        .testTarget(
            name: "VoiceBridgeSharedTests",
            dependencies: ["VoiceBridgeShared"]
        )
    ]
)
