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
import PaywallCore
import ReviewPrompt
import Testing
#if canImport(StoreKit)
import StoreKitPaywall
#endif

@Suite("MainActorConsumer")
struct MainActorConsumerTests {
    @Test("constructs and uses all HeirloomCore controllers and stores under MainActor default isolation")
    func allModulesCompileAndRun() async throws {
        let store = InMemoryKeyValueStore()
        let deviceID = store.deviceIdentity()
        #expect(!deviceID.isEmpty)

        let paywallService = SimulatedPaywallService()
        await paywallService.grantPro()
        let paywall = PaywallController(service: paywallService, openURL: { _ in })
        await paywall.refresh()
        #expect(paywall.isPro == true)
        let redeemURL = RedeemCodeURL.url(appID: "1234567890", code: "TEST")
        #expect(redeemURL.host == "apps.apple.com")
        await paywall.openRedeemCode(appID: "1234567890")
        #expect(paywall.isAwaitingExternalRedemption == true)

        #if canImport(StoreKit)
        let config = StoreKitPaywallConfiguration.lifetime(
            productID: "com.example.lifetime",
            trial: .days(14, anchor: .appTransaction(fallbackStore: store))
        )
        #expect(config.allProductIDs == ["com.example.lifetime"])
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
    }
}
