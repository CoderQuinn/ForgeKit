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

var forgeKitProductTargets: [String] = [
    "ForgeKit",
    "ForgeBase",
    "ForgeLogKit",
    "EchoForge",
    "ForgeRuleCore",
]
var forgeKitTargetDependencies: [Target.Dependency] = [
    "ForgeBase",
    "ForgeLogKit",
    "EchoForge",
    "ForgeRuleCore",
]
var forgeKitTestDependencies: [Target.Dependency] = [
    "ForgeKit",
    "ForgeBase",
    "ForgeLogKit",
    "EchoForge",
    "ForgeRuleCore",
]

if isApplePlatform {
    forgeKitProductTargets.append("TunForge")
    forgeKitTargetDependencies.append("TunForge")
    forgeKitTestDependencies.append("TunForge")
}

var products: [Product] = [
    .library(
        name: "ForgeKit",
        targets: forgeKitProductTargets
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
    .library(
        name: "EchoForge",
        targets: ["EchoForge"]
    ),
    .library(
        name: "ForgeRuleCore",
        targets: ["ForgeRuleCore"]
    ),
]

if isApplePlatform {
    products.append(contentsOf: [
        .library(
            name: "ForgeLogKitOC",
            targets: ["ForgeLogKitOC"]
        ),
        .library(
            name: "TunForge",
            targets: ["TunForge"]
        ),
        .library(
            name: "TunForgeCore",
            targets: ["TunForgeCore"]
        ),
    ])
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
        dependencies: forgeKitTargetDependencies,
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
    .target(
        name: "EchoForge",
        dependencies: [
            "ForgeBase",
            "ForgeLogKit",
            .product(name: "NIO", package: "swift-nio"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ],
        path: "Sources/EchoForge",
        swiftSettings: sharedSwiftSettings + [
            .define("FORGELOG_DISABLED", .when(configuration: .release)),
        ]
    ),
    .target(
        name: "libmaxminddb",
        path: "Sources/ForgeRuleCore/GeoMMDB/libmaxminddb",
        sources: [
            "src/data-pool.c",
            "src/maxminddb.c",
        ],
        publicHeadersPath: "include",
        cSettings: [
            .define("MMDB_UINT128_IS_BYTE_ARRAY"),
            .define("PACKAGE_VERSION", to: "\"0.1.0\""),
            .headerSearchPath("src"),
        ]
    ),
    .target(
        name: "GeoMMDBBridge",
        dependencies: ["libmaxminddb"],
        path: "Sources/ForgeRuleCore/GeoMMDB/GeoMMDBBridge",
        publicHeadersPath: "include",
        cSettings: [
            .define("MMDB_UINT128_IS_BYTE_ARRAY"),
        ]
    ),
    .target(
        name: "ForgeRuleCore",
        dependencies: ["GeoMMDBBridge", "ForgeBase"],
        path: "Sources/ForgeRuleCore",
        exclude: [
            "GeoMMDB/GeoMMDBBridge",
            "GeoMMDB/libmaxminddb",
        ],
        swiftSettings: sharedSwiftSettings
    ),
    .testTarget(
        name: "ForgeKitTests",
        dependencies: forgeKitTestDependencies,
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
    .testTarget(
        name: "EchoForgeTests",
        dependencies: [
            "EchoForge",
            "ForgeLogKit",
            "ForgeBase",
            .product(name: "NIO", package: "swift-nio"),
        ],
        path: "Tests/EchoForgeTests",
        swiftSettings: sharedSwiftSettings
    ),
    .testTarget(
        name: "ForgeRuleCoreTests",
        dependencies: ["ForgeRuleCore", "GeoMMDBBridge", "libmaxminddb"],
        path: "Tests/ForgeRuleCoreTests",
        resources: [
            .copy("Fixtures"),
        ],
        cSettings: [
            .define("MMDB_UINT128_IS_BYTE_ARRAY"),
        ],
        swiftSettings: sharedSwiftSettings
    ),
]

if isApplePlatform {
    targets.append(contentsOf: [
        .target(
            name: "ForgeLogKitOC",
            dependencies: ["ForgeLogKitC"],
            path: "Sources/ForgeLogKitOC",
            publicHeadersPath: "."
        ),
        .target(
            name: "Lwip",
            dependencies: ["ForgeLogKitC"],
            path: "Sources/Lwip",
            exclude: [
                "src/netif/slipif.c",
                "src/apps/lwiperf",
                "src/apps/http",
            ],
            publicHeadersPath: "custom/include",
            cSettings: [
                .headerSearchPath("custom"),
                .headerSearchPath("custom/include"),
                .headerSearchPath("src/include"),
                .define("LWIP_IOS", .when(platforms: [.iOS])),
                .define("LWIP_MACOS", .when(platforms: [.macOS])),
                .define("TUNFORGE_DEBUG", .when(configuration: .debug)),
                .define("TUNFORGE_RELEASE", .when(configuration: .release)),
            ]
        ),
        .target(
            name: "TunForgeCore",
            dependencies: [
                "Lwip",
                "ForgeLogKitOC",
                "ForgeLogKitC",
            ],
            path: "Sources/TunForgeCore",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("../Lwip/src/include"),
                .headerSearchPath("../Lwip/custom"),
                .define("TUNFORGE_DEBUG", .when(configuration: .debug)),
                .define("TUNFORGE_RELEASE", .when(configuration: .release)),
            ]
        ),
        .target(
            name: "TunForge",
            dependencies: ["TunForgeCore"],
            path: "Sources/TunForge",
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "TunForgeTests",
            dependencies: ["TunForge"],
            path: "Tests/TunForgeTests",
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "TunForgeCoreTests",
            dependencies: ["TunForgeCore"],
            path: "Tests/TunForgeCoreTests",
            cSettings: [
                .headerSearchPath("../../Sources/Lwip/src/include"),
                .headerSearchPath("../../Sources/Lwip/custom"),
                .headerSearchPath("../../Sources/Lwip/custom/include"),
                .headerSearchPath("../../Sources/TunForgeCore/include"),
                .headerSearchPath("../../Sources/TunForgeCore"),
            ]
        ),
    ])
}

let package = Package(
    name: "ForgeKit",
    platforms: [
        .macOS(.v13),
        .iOS(.v15),
    ],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
    ],
    targets: targets,
    swiftLanguageModes: [.v6]
)
