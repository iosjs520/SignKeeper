// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "GSACryptoKit",
    platforms: [
        .iOS(.v14),
        .macOS(.v11),
        .tvOS(.v14),
        .watchOS(.v7),
        .visionOS(.v1)
    ],
    products: [
        .library(
            name: "GSACryptoKit",
            targets: ["GSACryptoKit"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.3.1")
    ],
    targets: [
        .target(
            name: "GSACryptoKit",
            dependencies: [
                .product(name: "Crypto",        package: "swift-crypto"),
                .product(name: "CryptoExtras",  package: "swift-crypto")
            ],
            path: "Sources"
        )
    ]
)
