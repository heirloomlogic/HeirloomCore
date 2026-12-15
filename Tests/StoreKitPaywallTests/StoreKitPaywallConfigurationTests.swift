//
//  StoreKitPaywallConfigurationTests.swift
//  StoreKitPaywallTests
//

#if canImport(StoreKit)
import Foundation
import KeyValueStorage
import Testing

@testable import StoreKitPaywall

@Suite("StoreKitPaywallConfiguration")
struct StoreKitPaywallConfigurationTests {
    @Test("lifetime preset configures product ID, trial, and grandfather cutoff")
    func lifetimePreset() {
        let store = InMemoryKeyValueStore()
        let config = StoreKitPaywallConfiguration.lifetime(
            productID: "com.heirloomlogic.gibbous.lifetime",
            trial: .days(14, anchor: .appTransaction(fallbackStore: store)),
            grandfather: Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
        )

        #expect(config.lifetimeProductIDs == ["com.heirloomlogic.gibbous.lifetime"])
        #expect(config.subscriptionProductIDs.isEmpty)
        #expect(config.allProductIDs == ["com.heirloomlogic.gibbous.lifetime"])
        #expect(config.trial?.duration == .seconds(14 * 86_400))
        #expect(config.grandfather?.iOSBuildBefore == "100")
        #expect(config.grandfather?.macOSVersionBefore == "2.0")
    }

    @Test("subscriptions preset supports hybrid subscriptions + lifetime + trial")
    func subscriptionsPreset() {
        let store = InMemoryKeyValueStore()
        let config = StoreKitPaywallConfiguration.subscriptions(
            productIDs: ["com.example.monthly", "com.example.annual"],
            lifetimeProductIDs: ["com.example.lifetime"],
            trial: .weeks(1, anchor: .appTransaction(fallbackStore: store))
        )

        #expect(config.subscriptionProductIDs == ["com.example.monthly", "com.example.annual"])
        #expect(config.lifetimeProductIDs == ["com.example.lifetime"])
        #expect(
            config.allProductIDs == [
                "com.example.monthly", "com.example.annual", "com.example.lifetime",
            ]
        )
        #expect(config.trial?.duration == .seconds(7 * 86_400))
    }

    @Test("result builder DSL supports control flow, loops, and fluent Trial modifiers")
    func dslBuilder() {
        let includeAnnual = true
        let includeSupporter = false
        let extraLifetimes = ["com.example.founder", "com.example.patron"]
        let store = InMemoryKeyValueStore()

        let config = StoreKitPaywallConfiguration {
            Subscription("com.example.monthly")
            if includeAnnual {
                Subscription("com.example.annual")
            }
            if includeSupporter {
                Lifetime("com.example.supporter")
            } else {
                Lifetime("com.example.lifetime")
            }
            for id in extraLifetimes {
                Lifetime(id)
            }
            Trial.weeks(2, anchor: .appTransaction(fallbackStore: store))
                .clockSkewTolerance(.seconds(120))
            Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
        }

        #expect(config.subscriptionProductIDs == ["com.example.monthly", "com.example.annual"])
        #expect(
            config.lifetimeProductIDs == [
                "com.example.lifetime", "com.example.founder", "com.example.patron",
            ]
        )
        #expect(config.trial?.duration == .seconds(14 * 86_400))
        #expect(config.trial?.clockSkewTolerance == .seconds(120))
        #expect(config.grandfather?.iOSBuildBefore == "100")
        #expect(config.grandfather?.macOSVersionBefore == "2.0")
    }

    @Test("negative Trial durations and clock-skew tolerances clamp to zero")
    func negativeTrialValuesClamp() {
        let store = InMemoryKeyValueStore()
        let zeroDays = Trial.days(-5, anchor: .appTransaction(fallbackStore: store))
        #expect(zeroDays.duration == .zero)

        let zeroWeeks = Trial.weeks(-2, anchor: .appTransaction(fallbackStore: store))
        #expect(zeroWeeks.duration == .zero)

        let custom = Trial(
            duration: .seconds(-10),
            anchor: .appTransaction(fallbackStore: store)
        )
        .clockSkewTolerance(.seconds(-30))
        #expect(custom.duration == .zero)
        #expect(custom.clockSkewTolerance == .zero)
    }

    @Test("StoreKitAppVersion compares numeric dot versions and fails closed on malformed input")
    func versionComparison() {
        #expect(StoreKitAppVersion.isEarlier("1.9", than: "1.10") == true)
        #expect(StoreKitAppVersion.isEarlier("1.10", than: "1.9") == false)
        #expect(StoreKitAppVersion.isEarlier("1.9.9", than: "2.0") == true)
        #expect(StoreKitAppVersion.isEarlier("2.0", than: "2.0.0") == false)
        #expect(StoreKitAppVersion.isEarlier("2.0.0", than: "2.0") == false)
        #expect(StoreKitAppVersion.isEarlier("2.0.1", than: "2.0") == false)
        #expect(StoreKitAppVersion.isEarlier("42", than: "100") == true)
        #expect(StoreKitAppVersion.isEarlier("100", than: "42") == false)
        #expect(StoreKitAppVersion.isEarlier(" 1.5 ", than: "2.0") == true)

        #expect(StoreKitAppVersion.isEarlier("", than: "2.0") == false)
        #expect(StoreKitAppVersion.isEarlier("1.0", than: "") == false)
        #expect(StoreKitAppVersion.isEarlier("1.0-beta", than: "2.0") == false)
        #expect(StoreKitAppVersion.isEarlier("abc", than: "2.0") == false)
        #expect(StoreKitAppVersion.isEarlier("1..0", than: "2.0") == false)
    }

    @Test("Trial.days and Trial.weeks clamp huge counts without overflowing Duration")
    func massiveTrialValuesClampSafely() {
        let store = InMemoryKeyValueStore()
        let maxDays = Trial.days(Int.max, anchor: .appTransaction(fallbackStore: store))
        #expect(maxDays.duration == .seconds(Int64(36_500) * 86_400))

        let maxWeeks = Trial.weeks(Int.max, anchor: .appTransaction(fallbackStore: store))
        #expect(maxWeeks.duration == .seconds(Int64(5_200) * 7 * 86_400))
    }

    @Test("Grandfather platform initializers select per-platform cutoffs and fail closed on unknown")
    func grandfatherPlatformInitializer() {
        let rule = Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
        #expect(rule.iOSBuildBefore == "100")
        #expect(rule.macOSVersionBefore == "2.0")
        #expect(rule.tvOSBuildBefore == nil)
        #expect(rule.visionOSBuildBefore == nil)
        #expect(rule.cutoff(for: .macOS) == "2.0")
        #expect(rule.cutoff(for: .iOS) == "100")
        #expect(rule.cutoff(for: .tvOS) == nil)
        #expect(rule.cutoff(for: .visionOS) == nil)
        #expect(rule.cutoff(for: .unknown) == nil)
        #expect(rule.cutoff(for: nil) == nil)

        let macOnly = Grandfather(macOSVersionBefore: "2.0", visionOSBuildBefore: "50")
        #expect(macOnly.iOSBuildBefore == nil)
        #expect(macOnly.cutoff(for: .macOS) == "2.0")
        #expect(macOnly.cutoff(for: .visionOS) == "50")

        let tvOnly = Grandfather(tvOSBuildBefore: "200")
        #expect(tvOnly.cutoff(for: .tvOS) == "200")
        #expect(tvOnly.cutoff(for: .iOS) == nil)

        let visionOnly = Grandfather(visionOSBuildBefore: "300")
        #expect(visionOnly.cutoff(for: .visionOS) == "300")
        #expect(visionOnly.cutoff(for: .macOS) == nil)

        let explicit = Grandfather(
            iOSBuildBefore: "100",
            macOSVersionBefore: "2.0",
            tvOSBuildBefore: "200",
            visionOSBuildBefore: "300"
        )
        #expect(explicit.cutoff(for: .tvOS) == "200")
        #expect(explicit.cutoff(for: .visionOS) == "300")
    }

    @Test("Version comparison supports large 64-bit build numbers on all platforms")
    func large64BitBuildComparison() {
        #expect(StoreKitAppVersion.isEarlier("202604121430", than: "202604130000") == true)
        #expect(StoreKitAppVersion.isEarlier("202604130000", than: "202604121430") == false)
    }

    @Test("configuration DSL supports #available blocks")
    func builderSupportsAvailabilityChecks() {
        let config = StoreKitPaywallConfiguration {
            Lifetime("com.example.lifetime")
            if #available(macOS 15, iOS 18, *) {
                Subscription("com.example.monthly")
            }
        }

        #expect(config.lifetimeProductIDs == ["com.example.lifetime"])
        #expect(config.subscriptionProductIDs == ["com.example.monthly"])
    }

    @Test("StoreKitAppVersion.isValid accepts numeric dot versions and rejects malformed strings")
    func appVersionValidation() {
        #expect(StoreKitAppVersion.isValid("1") == true)
        #expect(StoreKitAppVersion.isValid("2.0") == true)
        #expect(StoreKitAppVersion.isValid("1.2.30") == true)
        #expect(StoreKitAppVersion.isValid("202604121430") == true)
        #expect(StoreKitAppVersion.isValid("") == false)
        #expect(StoreKitAppVersion.isValid("   ") == false)
        #expect(StoreKitAppVersion.isValid("1.") == false)
        #expect(StoreKitAppVersion.isValid(".1") == false)
        #expect(StoreKitAppVersion.isValid("1..2") == false)
        #expect(StoreKitAppVersion.isValid("v2.0") == false)
        #expect(StoreKitAppVersion.isValid("2.0-beta") == false)
    }
}
#endif
