// swift-tools-version: 6.2

import PackageDescription

let librarySwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "HeirloomCore",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .tvOS(.v18),
        .watchOS(.v11),
        .visionOS(.v2),
        .macCatalyst(.v18),
    ],
    products: [
        .library(name: "KeyValueStorage", targets: ["KeyValueStorage"]),
        .library(name: "PaywallCore", targets: ["PaywallCore"]),
        .library(name: "StoreKitPaywall", targets: ["StoreKitPaywall"]),
        .library(name: "Killswitch", targets: ["Killswitch"]),
        .library(name: "Analytics", targets: ["Analytics"]),
        .library(name: "FeatureFlags", targets: ["FeatureFlags"]),
        .library(name: "ReviewPrompt", targets: ["ReviewPrompt"]),
        .library(name: "LoginItem", targets: ["LoginItem"]),
    ],
    targets: [
        .target(
            name: "HeirloomSupport",
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "KeyValueStorage",
            dependencies: ["HeirloomSupport"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "PaywallCore",
            dependencies: ["HeirloomSupport", "KeyValueStorage"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "StoreKitPaywall",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "PaywallCore"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "Killswitch",
            dependencies: ["HeirloomSupport"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "Analytics",
            dependencies: ["HeirloomSupport", "KeyValueStorage"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "FeatureFlags",
            dependencies: ["HeirloomSupport", "KeyValueStorage"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "ReviewPrompt",
            dependencies: ["HeirloomSupport", "KeyValueStorage"],
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "LoginItem",
            dependencies: ["HeirloomSupport", "KeyValueStorage"],
            swiftSettings: librarySwiftSettings
        ),
        .testTarget(
            name: "HeirloomSupportTests",
            dependencies: ["HeirloomSupport"]
        ),
        .testTarget(
            name: "KeyValueStorageTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage"]
        ),
        .testTarget(
            name: "PaywallCoreTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "PaywallCore"]
        ),
        .testTarget(
            name: "StoreKitPaywallTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "PaywallCore", "StoreKitPaywall"]
        ),
        .testTarget(
            name: "KillswitchTests",
            dependencies: ["HeirloomSupport", "Killswitch"]
        ),
        .testTarget(
            name: "AnalyticsTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "Analytics"]
        ),
        .testTarget(
            name: "FeatureFlagsTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "FeatureFlags"]
        ),
        .testTarget(
            name: "ReviewPromptTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "ReviewPrompt"]
        ),
        .testTarget(
            name: "LoginItemTests",
            dependencies: ["HeirloomSupport", "KeyValueStorage", "LoginItem"]
        ),
        .testTarget(
            name: "MainActorConsumerTests",
            dependencies: [
                "KeyValueStorage",
                "PaywallCore",
                "StoreKitPaywall",
                "Killswitch",
                "Analytics",
                "FeatureFlags",
                "ReviewPrompt",
                "LoginItem",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ]
)
