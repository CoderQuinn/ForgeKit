// swift-tools-version: 6.3

import PackageDescription

let sharedSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
let isApplePlatform = true
#else
let isApplePlatform = false
#endif

var products: [Product] = [
    .library(
        name: "ForgeKit",
        targets: [
            "ForgeKit",
            "ForgeBase",
            "ForgeLogKit",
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
    .library(
        name: "ForgeLogKit",
        targets: ["ForgeLogKit"]
    ),
    .library(
        name: "ForgeLogKitC",
        targets: ["ForgeLogKitC"]
    ),
]

if isApplePlatform {
    products.append(
        .library(
            name: "ForgeLogKitOC",
            targets: ["ForgeLogKitOC"]
        )
    )
}

var forgeLogKitTestDependencies: [Target.Dependency] = [
    "ForgeLogKit",
    "ForgeLogKitC",
    "ForgeLogKitCTestSupport",
]
if isApplePlatform {
    forgeLogKitTestDependencies.append("ForgeLogKitOC")
}

var targets: [Target] = [
    .target(
        name: "ForgeKit",
        dependencies: [
            "ForgeBase",
            "ForgeLogKit",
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
    .target(
        name: "ForgeLogKitC",
        path: "Sources/ForgeLogKitC",
        publicHeadersPath: "."
    ),
    .target(
        name: "ForgeLogKit",
        dependencies: ["ForgeLogKitC"],
        path: "Sources/ForgeLogKit",
        swiftSettings: sharedSwiftSettings
    ),
    .target(
        name: "ForgeLogKitCTestSupport",
        dependencies: ["ForgeLogKitC"],
        path: "Tests/ForgeLogKitCTestSupport",
        publicHeadersPath: "."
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
    .testTarget(
        name: "ForgeLogKitTests",
        dependencies: forgeLogKitTestDependencies,
        path: "Tests/ForgeLogKitTests",
        swiftSettings: sharedSwiftSettings
    ),
]

if isApplePlatform {
    targets.append(
        .target(
            name: "ForgeLogKitOC",
            dependencies: ["ForgeLogKitC"],
            path: "Sources/ForgeLogKitOC",
            publicHeadersPath: "."
        )
    )
}

let package = Package(
    name: "ForgeKit",
    platforms: [
        .macOS(.v13),
        .iOS(.v15),
    ],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v6]
)
