# HeirloomCore

Lightweight, zero-dependency Swift 6.2 modules for Apple platforms and Linux — no Redux architecture, no macros, and no `swift-syntax`.

## Overview

HeirloomCore provides focused, hardened building blocks behind standard SwiftUI `@Observable` controllers and plain Swift services:

| Product | Purpose | Apple Platforms | Linux (Swift 6.2+) |
|---|---|---|---|
| `KeyValueStorage` | Type-safe `Codable` persistence (`KVKey`, `UserDefaults`, `Keychain`, in-memory, `deviceIdentity()`) | Yes (`KeychainKeyValueStore` requires `Security`) | Yes (except `KeychainKeyValueStore`) |
| `PaywallCore` | Entitlement snapshots, reverse-trial math, `ResilientPaywallService`, `SimulatedPaywallService`, `PaywallController` | Yes | Yes (non-SwiftUI core) |
| `StoreKitPaywall` | StoreKit 2 entitlement reader, purchase/restore/sync, 14-day reverse trial, grandfathering | Yes | Apple-only (`StoreKit`) |
| `Killswitch` | Remote minimum-version & blocked-range enforcement via `KillswitchService` and `KillswitchController` | Yes | Yes (non-SwiftUI core) |
| `Analytics` | Serialized FIFO `AnalyticsClient`, screen stack, consent persistence, property diffing, `ConsoleAnalyticsService`, `RecordingAnalyticsService` | Yes | Yes (non-SwiftUI core) |
| `FeatureFlags` | Deterministic FNV-1a/fmix64 rollout & variant bucketing, governance, `HTTPFeatureFlagsService`, `FlagEvaluator`, `FeatureFlagsController` | Yes | Yes (non-SwiftUI core) |
| `ReviewPrompt` | `KeyValueStorage`-backed StoreKit `requestReview` throttling, cooldowns, and scene-safe SwiftUI/UIKit/AppKit presentation | Yes | Yes (non-SwiftUI core) |
| `LoginItem` | Optional macOS `SMAppService.mainApp` login-item helper with optimistic UI reconciliation and optional `KeyValueStorage` mirroring | Yes (no-op off macOS) | Yes (no-op stub) |

## Requirements

- Swift 6.2+ (`swift-tools-version: 6.2`)
- Apple platforms: macOS 15+, iOS 18+, tvOS 18+, watchOS 11+, visionOS 2+, Mac Catalyst 18+
- Linux: Ubuntu / Amazon Linux with Swift 6.2+
- **External dependencies:** none (`dependencies: []`)

## Installation

Add `HeirloomCore` in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/heirloomlogic/HeirloomCore.git", from: "1.0.0"),
]
```

And depend only on the products your target uses:

```swift
.target(
    name: "MyApp",
    dependencies: [
        .product(name: "KeyValueStorage", package: "HeirloomCore"),
        .product(name: "PaywallCore", package: "HeirloomCore"),
        .product(name: "StoreKitPaywall", package: "HeirloomCore"),
        .product(name: "Killswitch", package: "HeirloomCore"),
        .product(name: "Analytics", package: "HeirloomCore"),
        .product(name: "FeatureFlags", package: "HeirloomCore"),
        .product(name: "ReviewPrompt", package: "HeirloomCore"),
        .product(name: "LoginItem", package: "HeirloomCore"),
    ]
)
```

## Quick Start

### KeyValueStorage

```swift
import KeyValueStorage

extension KVKey where Value == Bool {
    static let hasCompletedOnboarding = KVKey<Bool>("onboarding.completed")
}

let prefs = UserDefaultsKeyValueStore()
prefs.setValue(true, for: .hasCompletedOnboarding)

let keychain = KeychainKeyValueStore()
let deviceID = keychain.deviceIdentity()
```

### PaywallCore + StoreKitPaywall

```swift
import KeyValueStorage
import PaywallCore
import StoreKitPaywall
import SwiftUI

let keychain = KeychainKeyValueStore()
let config = StoreKitPaywallConfiguration.lifetime(
    productID: "com.example.app.lifetime",
    trial: .days(14, anchor: .appTransaction(fallbackStore: keychain)),
    grandfather: Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
)
let storeKit = StoreKitPaywallService(configuration: config)
let resilient = ResilientPaywallService(base: storeKit, store: keychain)
let paywall = PaywallController(service: resilient, hydratedFrom: keychain)

struct RootView: View {
    var body: some View {
        ContentView()
            .task { paywall.startObserving() }
            .storeKitPaywallService(storeKit)
            .paywallSheet(controller: paywall) {
                UnlockSheet(reason: paywall.requestedReason)
            }
    }
}

struct SettingsView: View {
    let paywall: PaywallController

    var body: some View {
        Form {
            RedeemCodeButton(controller: paywall, appID: "1234567890")
        }
    }
}
```

### Killswitch

```swift
import Killswitch
import SwiftUI

let killswitchService = KillswitchService.live(
    endpoint: URL(string: "https://config.example.com/killswitch")!,
    cacheLifetime: .seconds(900)
)
let killswitch = KillswitchController(service: killswitchService)

ContentView()
    .task { await killswitch.fetch() }
    .killswitchBlocker(controller: killswitch)
```

### Analytics

```swift
import Analytics
import KeyValueStorage
import SwiftUI

let analytics = AnalyticsClient(
    service: ConsoleAnalyticsService(),
    preferences: UserDefaultsKeyValueStore()
)

ContentView()
    .trackScreen("Home", client: analytics)
```

### FeatureFlags

```swift
import FeatureFlags
import KeyValueStorage
import SwiftUI

let newOnboarding = BoolFlag("new_onboarding", default: false)
let flags = FeatureFlagsController(
    service: HTTPFeatureFlagsService(url: URL(string: "https://config.example.com/flags")!),
    keyValueStore: UserDefaultsKeyValueStore(),
    deviceID: keychain.deviceIdentity()
)

ContentView()
    .task { await flags.refresh() }
    .recordsExposure(of: newOnboarding, controller: flags)
```

### ReviewPrompt

```swift
import KeyValueStorage
import ReviewPrompt
import SwiftUI

let reviewPrompt = ReviewPromptController(
    store: UserDefaultsKeyValueStore()
)

ContentView()
    .reviewPrompt(controller: reviewPrompt)
    .onAppear { reviewPrompt.recordLaunch() }
```

`ReviewPromptController` persists prompt dates, launch counts, positive engagement events, and paywall/error cooldowns under `"heirloom.reviewPrompt.history.v1"`, never prompts on launch #1, and waits for an active foreground scene before invoking StoreKit `requestReview`.

## Storage & Cache Compatibility

Existing persisted keys from Swidux (`"swidux.deviceID"`, `"swidux.paywall.lastKnownEntitlement.v3"`, `"swidux.storekit.trialStartDate.v1"`, `"swidux.storekit.trialLastSeenDate.v1"`, `"swidux.featureFlags.config.v3"`, and `"swidux-killswitch"` / `"swidux-killswitch.json"`) are preserved so apps migrating from Swidux keep existing user device identities, reverse trials, and cached state intact.

## License

MIT License. See [LICENSE](LICENSE).
