// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SideSign",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
        .visionOS(.v1)
    ],

    products: [
        .library(
            name: "SideSign",
            type: .static,
            targets: ["SideSign"]
        ),
    ],

    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git",    exact: "4.3.1"),

        .package(name: "CodeSignKit", path: "../CodeSignKit"),
        .package(name: "GSACryptoKit", path: "../GSACryptoKit"),
        .package(name: "libdeflate", path: "../libdeflate"),
        .package(name: "AnisetteKit", path: "../AnisetteKit"),

    ],

    targets: [
        .target(
            name: "SideSign",
            dependencies: [
                .product(name: "libdeflate", package: "libdeflate"),
                .product(name: "Crypto", package: "swift-crypto"),
                "AnisetteKit",
                "CodeSignKit",
                "GSACryptoKit"
            ],
            path: "Sources"
        )
    ],

    swiftLanguageModes: [.v6],
    cLanguageStandard: .gnu11
)
