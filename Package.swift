// swift-tools-version: 6.3

import PackageDescription

let sharedSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "ForgeKit",
    platforms: [
        .macOS(.v13),
        .iOS(.v15),
    ],
    products: [
        .library(
            name: "ForgeKit",
            targets: [
                "ForgeKit",
                "ForgeBase",
            ]
        ),
        .library(
            name: "ForgeBase",
            targets: ["ForgeBase"]
        ),
        .library(
            name: "ForgeBaseC",
            targets: ["ForgeBaseC"]
        ),
    ],
    targets: [
        .target(
            name: "ForgeKit",
            dependencies: [
                "ForgeBase",
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ForgeBase",
            dependencies: ["ForgeBaseC"],
            path: "Sources/ForgeBase",
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "ForgeBaseC",
            path: "Sources/ForgeBaseC",
            publicHeadersPath: "include",
            cSettings: [
                .define("FORGEBASE", to: "1"),
            ]
        ),
        .testTarget(
            name: "ForgeKitTests",
            dependencies: ["ForgeKit"],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ForgeBaseTests",
            dependencies: ["ForgeBase", "ForgeBaseC"],
            path: "Tests/ForgeBaseTests",
            swiftSettings: sharedSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
