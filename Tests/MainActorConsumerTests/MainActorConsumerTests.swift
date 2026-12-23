//
//  MainActorConsumerTests.swift
//  MainActorConsumerTests
//
//  Verifies that a consumer target compiled with `.defaultIsolation(MainActor.self)`
//  can import and use all public HeirloomCore modules cleanly without isolation errors.
//

import Analytics
import FeatureFlags
import Foundation
import KeyValueStorage
import Killswitch
import LoginItem
import PaywallCore
import ReviewPrompt
import Testing
#if canImport(StoreKit)
import StoreKit
import StoreKitPaywall
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

@Suite("MainActorConsumer")
struct MainActorConsumerTests {
    @Test("constructs and uses all HeirloomCore controllers and stores under MainActor default isolation")
    func allModulesCompileAndRun() async throws {
        let store = InMemoryKeyValueStore()
        let deviceID = store.deviceIdentity()
        #expect(!deviceID.isEmpty)

        let groupID = "heirloomcore.tests.mainactor.\(UUID().uuidString)"
        let teamID = "TEAMID1234"
        let resolvedSuiteName = AppGroupDefaults.suiteName(
            groupIdentifier: groupID,
            teamIdentifier: teamID
        )
        #expect(!resolvedSuiteName.isEmpty)
        #expect(
            AppGroupDefaults.suiteName(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: teamID,
                format: .teamPrefixed
            ) == "TEAMID1234.group.com.example.app"
        )
        #expect(
            AppGroupDefaults.suiteName(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: teamID,
                format: .bare
            ) == "group.com.example.app"
        )
        let sourceSuiteName = "heirloomcore.tests.mainactor.src.\(UUID().uuidString)"
        let sourceDefaults = try #require(UserDefaults(suiteName: sourceSuiteName))
        defer { sourceDefaults.removePersistentDomain(forName: sourceSuiteName) }
        let appGroupDefaults = try #require(
            AppGroupDefaults.userDefaults(groupIdentifier: groupID, teamIdentifier: teamID)
        )
        defer { appGroupDefaults.removePersistentDomain(forName: resolvedSuiteName) }
        let appGroupStore = try #require(
            UserDefaultsKeyValueStore(appGroupIdentifier: groupID, teamIdentifier: teamID)
        )
        let migratedKey = KVKey<String>("mainactor.migrated")
        let sourceKVStore = UserDefaultsKeyValueStore(suite: sourceDefaults)
        sourceKVStore.setValue("carried-over", for: migratedKey)
        #expect(appGroupStore.seedMissingValues(from: sourceDefaults, keys: [migratedKey.name]) == [migratedKey.name])
        #expect(appGroupStore.value(migratedKey) == "carried-over")
        #expect(appGroupDefaults.seedMissingValues(from: sourceDefaults, keys: [migratedKey.name]).isEmpty)
        let detachedRead = await Task.detached {
            appGroupStore.value(migratedKey)
        }.value
        #expect(detachedRead == "carried-over")

        let paywallService = SimulatedPaywallService()
        await paywallService.grantPro()
        let paywall = PaywallController(service: paywallService, openURL: { _ in })
        await paywall.refresh()
        #expect(paywall.isPro == true)
        #expect(paywall.isRestoring == false)
        let restoreTask = paywall.startRestore()
        #expect(paywall.isRestoring == true)
        await restoreTask?.value
        #expect(paywall.isRestoring == false)
        paywall.clearError()
        #expect(paywall.error == nil)
        let mirror = EntitlementMirror(snapshot: paywall.snapshot)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(mirror == EntitlementMirror(isUnlocked: true, trialEndsAt: nil))
        #expect(mirror.hasAccess(at: now) == true)
        #expect(mirror.nextTransitionDate(after: now) == nil)
        let trialEnd = now.addingTimeInterval(86_400)
        let trialMirror = EntitlementMirror(isUnlocked: false, trialEndsAt: trialEnd)
        #expect(trialMirror.hasAccess(at: now) == true)
        #expect(trialMirror.nextTransitionDate(after: now) == trialEnd)
        let encodedMirror = try JSONEncoder().encode(trialMirror)
        let decodedMirror = try JSONDecoder().decode(EntitlementMirror.self, from: encodedMirror)
        #expect(decodedMirror == trialMirror)
        let backgroundCheck = await Task.detached {
            decodedMirror.hasAccess(at: trialEnd)
        }.value
        #expect(backgroundCheck == false)
        let redeemURL = RedeemCodeURL.url(appID: "1234567890", code: "TEST")
        #expect(redeemURL.host == "apps.apple.com")
        let opened = await paywall.openRedeemCode(appID: "1234567890")
        #expect(opened == true)
        #expect(paywall.isAwaitingExternalRedemption == true)
        #expect(paywall.isRedeemingCode == false)

        let decliningPaywall = PaywallController(service: paywallService, openURL: { _ in false })
        let declined = await decliningPaywall.openRedeemCode(appID: "1234567890")
        #expect(declined == false)
        #expect(decliningPaywall.isAwaitingExternalRedemption == false)
        #if canImport(SwiftUI)
        _ = Text("Root").paywallSheet(controller: paywall) {
            Text("Upgrade")
        }
        _ = Text("Root").paywallSheet(controller: paywall) { reason in
            Text(reason)
        }
        #endif

        #if canImport(StoreKit)
        #expect(RedeemCodeCancellation.isCancellation(StoreKitError.userCancelled) == true)
        let config = StoreKitPaywallConfiguration.lifetime(
            productID: "com.example.lifetime",
            trial: .days(14, anchor: .appTransaction(fallbackStore: store))
        )
        #expect(config.allProductIDs == ["com.example.lifetime"])
        let sampleProduct = StoreKitProduct(
            id: "com.example.lifetime",
            displayName: "Pro Lifetime",
            description: "Permanent unlock.",
            displayPrice: "$19.99",
            price: 19.99,
            kind: .lifetime
        )
        let mockStoreKitService = StoreKitPaywallService.mock(
            configuration: config,
            products: [sampleProduct],
            isPro: true,
            hasPermanentLicense: true
        )
        let resilientStore = InMemoryKeyValueStore()
        let resilientService = ResilientPaywallService(
            base: mockStoreKitService,
            store: resilientStore,
            maxAttempts: 1,
            now: { now }
        )
        let purchaseController = PaywallController(
            service: resilientService,
            hydratedFrom: resilientStore,
            now: now,
            openURL: { _ in }
        )
        #expect(purchaseController.isPurchasing == false)
        #expect(purchaseController.isBusy == false)
        let purchaseCoordinator = StoreKitPurchaseCoordinator(
            service: mockStoreKitService,
            controller: purchaseController
        )
        let loadedProducts = await purchaseCoordinator.loadProducts()
        #expect(loadedProducts == [sampleProduct])
        #expect(purchaseCoordinator.primaryProduct == sampleProduct)
        #if !os(visionOS)
        let purchaseOutcome = await purchaseCoordinator.purchase(sampleProduct)
        #expect(purchaseOutcome == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        #expect(purchaseController.isPaid == true)
        let hydratedPurchaseController = PaywallController(
            service: ResilientPaywallService(
                base: MockPaywallService(),
                store: resilientStore,
                maxAttempts: 1,
                now: { now }
            ),
            hydratedFrom: resilientStore,
            now: now,
            openURL: { _ in }
        )
        #expect(hydratedPurchaseController.hasPermanentLicense == true)
        #expect(hydratedPurchaseController.isPaid == true)
        let startedPurchase = purchaseCoordinator.startPurchase(sampleProduct.id)
        #expect(purchaseCoordinator.isPurchasing == true)
        let startedOutcome = await startedPurchase?.value
        #expect(startedOutcome == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        #expect(purchaseCoordinator.isPurchasing == false)
        #endif
        let injectableCoordinator = StoreKitPurchaseCoordinator(
            controller: PaywallController(service: MockPaywallService(), openURL: { _ in }),
            loadProducts: { [sampleProduct] },
            purchaseProduct: { _ in .pending }
        )
        _ = await injectableCoordinator.loadProduct(id: sampleProduct.id)
        #if !os(visionOS)
        _ = await injectableCoordinator.purchase(sampleProduct.id)
        #expect(injectableCoordinator.notice == .pendingApproval)
        injectableCoordinator.clearNotice()
        #expect(injectableCoordinator.notice == nil)
        #endif
        #if canImport(SwiftUI)
        var presented = false
        let binding = Binding(get: { presented }, set: { presented = $0 })
        _ = RedeemCodeButton(
            LocalizedStringResource("Redeem Offer"),
            controller: paywall,
            isPresented: binding,
            productIDs: config.allProductIDs,
            onCompletion: { outcome in
                if case .cancelled = outcome { _ = outcome }
            }
        )
        _ = Text("Settings").redeemCodeSheet(
            isPresented: binding,
            controller: paywall,
            productIDs: config.allProductIDs,
            onCompletion: { _ in },
            shouldFinishTransaction: { config.allProductIDs.contains($0) }
        )
        _ = Text("Settings").redeemCodeSheet(isPresented: binding, controller: paywall) { outcome in
            if case .cancelled = outcome { _ = outcome }
        }
        _ = RedeemCodeButton("Redeem", controller: paywall) { outcome in
            if case .cancelled = outcome { _ = outcome }
        }
        #endif
        #endif

        let killswitch = KillswitchController(
            service: .mock(result: { KillswitchConfig(minimumSupportedVersion: "2.0.0") }),
            appVersion: { "1.0.0" },
            openURL: { _ in }
        )
        await killswitch.fetch()
        #expect(killswitch.verdict == .blocked(title: nil, message: nil, updateURL: nil))

        let analyticsRecorder = RecordingAnalyticsService()
        let analytics = AnalyticsClient(service: analyticsRecorder, preferences: store)
        analytics.track("launch")
        await analytics.flush()
        #expect(await analyticsRecorder.trackedEvents == [AnalyticsEvent("launch")])

        let flag = BoolFlag("feature_x", default: false)
        let flags = FeatureFlagsController(
            service: StaticFeatureFlagsService(
                config: FeatureFlagsConfig(version: 1, flags: ["feature_x": .boolean(rollout: 100)])
            ),
            keyValueStore: store,
            deviceID: deviceID
        )
        await flags.refresh()
        #expect(flags.isEnabled(flag) == true)

        let reviewPrompt = ReviewPromptController(
            store: store,
            configuration: ReviewPromptConfiguration(
                minimumLaunchCount: 2,
                minimumPositiveEvents: 1,
                minimumTimeSinceFirstLaunch: .zero,
                presentationDelay: .zero
            ),
            appVersion: { "1.0.0" }
        )
        reviewPrompt.recordLaunch()
        reviewPrompt.recordLaunch()
        let queued = reviewPrompt.recordPositiveEvent(requestReviewIfEligible: true)
        #expect(queued == ReviewPromptController.isSupported)

        let testablePrompt = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: ReviewPromptConfiguration(
                minimumLaunchCount: 0,
                minimumActiveDays: 2,
                minimumPositiveEvents: 1,
                minimumTimeSinceFirstLaunch: .zero,
                presentationDelay: .zero
            ),
            appVersion: { "1.0.0" },
            isSupported: true,
            sleep: { _ in }
        )
        #expect(testablePrompt.recordActiveDay() == true)
        #expect(testablePrompt.recordActiveDay() == false)
        testablePrompt.recordPositiveEvent()
        #expect(testablePrompt.eligibility() == .insufficientActiveDays(current: 1, required: 2))
        testablePrompt.isEnabled = false
        #expect(testablePrompt.eligibility() == .disabled)
        #expect(testablePrompt.presentPendingPrompt { Issue.record("Disabled prompt presented") } == false)
        #expect(
            ReviewPromptURL.writeReviewURL(appID: "id1234567890")?.absoluteString
                == "https://apps.apple.com/app/id1234567890?action=write-review"
        )

        @MainActor
        final class LoginBox {
            var enabled = false
        }
        let loginBox = LoginBox()
        let loginItem = LoginItemController(
            isEnabled: { loginBox.enabled },
            setEnabled: { loginBox.enabled = $0 },
            mirrorStore: store
        )
        #expect(loginItem.isEnabled == false)
        #expect(loginItem.setEnabled(true) == true)
        #expect(loginItem.isEnabled == true)
        #expect(store.value(.launchAtLoginEnabled) == true)
        loginBox.enabled = false
        #expect(loginItem.sync() == false)
        #expect(loginItem.isEnabled == false)
        #expect(store.value(.launchAtLoginEnabled) == false)
    }
}
