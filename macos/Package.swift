// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "LanArk",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "LanArk", targets: ["LanArk"])
    ],
    targets: [
        .executableTarget(
            name: "LanArk",
            path: "Sources/LanArk"
        )
    ]
)
