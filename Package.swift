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
            targets: ["ForgeKit"]
        ),
    ],
    targets: [
        .target(
            name: "ForgeKit",
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "ForgeKitTests",
            dependencies: ["ForgeKit"],
            swiftSettings: sharedSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
