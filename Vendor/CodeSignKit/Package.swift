// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "CodeSignKit",
    platforms: [
        .iOS(.v14),
        .macOS(.v11),
        .tvOS(.v14),
        .watchOS(.v7),
        .visionOS(.v1)
    ],
    products: [
        .library(
            name: "CodeSignKit",
            targets: ["CodeSignKit"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.3.1"),
        .package(url: "https://github.com/apple/swift-asn1.git",   exact: "1.6.0")
    ],
    targets: [
        .target(
            name: "CodeSignKit",
            dependencies: [
                .product(name: "Crypto",        package: "swift-crypto"),
                .product(name: "CryptoExtras",  package: "swift-crypto"),
                .product(name: "SwiftASN1",     package: "swift-asn1")
            ],
            path: "Sources"
        )
    ]
)
