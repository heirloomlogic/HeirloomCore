//
//  StoreKitPaywallServiceTests.swift
//  StoreKitPaywallTests
//

#if canImport(StoreKit)
import Foundation
import KeyValueStorage
import SwiftUI
import Synchronization
import Testing

@testable import PaywallCore
@testable import StoreKitPaywall

#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

@Suite("StoreKitPaywallService")
struct StoreKitPaywallServiceTests {
    // MARK: - Lifetime & Trial lifecycle (Gibbous / Kitaka flow)

    @Test("app-level trial anchored to AppTransaction is active, expires live, and clears on lifetime purchase")
    func trialToExpiredToLifetimeFlow() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(installDate.addingTimeInterval(3 * 86_400))  // Day 3 of 14
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "1.0"
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.gibbous.lifetime",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { clock.withLock { $0 } }
        )

        // Day 3: active trial, full access granted, not paid yet.
        let active = try await service.customerInfo()
        #expect(active.isPro == false)
        #expect(active.hasPermanentLicense == false)
        #expect(active.isPaid == false)
        #expect(active.isGateSatisfied == true)
        #expect(active.trial == .active(startedAt: installDate, expiresAt: installDate.addingTimeInterval(14 * 86_400)))
        #expect(active.trial.daysRemaining(from: clock.withLock { $0 }) == 11)

        // Day 15: trial expired, gate drops to free mode.
        clock.withLock { $0 = installDate.addingTimeInterval(15 * 86_400) }
        let expired = try await service.customerInfo()
        #expect(expired.isGateSatisfied == false)
        #expect(expired.isPaid == false)
        #expect(expired.trial == .expired(endedAt: installDate.addingTimeInterval(14 * 86_400)))

        // User purchases the one-time lifetime unlock.
        #if !os(visionOS)
        let finishTracker = FinishTracker()
        let tx = StoreKitTransactionRecord(
            id: 101,
            productID: "com.heirloomlogic.gibbous.lifetime",
            purchaseDate: clock.withLock { $0 },
            finish: { finishTracker.record(101) }
        )
        await backend.setNextPurchaseOutcome(.success(tx))

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let initialStreamed = await iterator.next()
        #expect(initialStreamed == expired)

        let result = try await service.purchase("com.heirloomlogic.gibbous.lifetime")
        guard case .purchased(let unlocked) = result else {
            Issue.record("Expected .purchased, got \(result)")
            return
        }
        #expect(unlocked.hasPermanentLicense == true)
        #expect(unlocked.isPaid == true)
        #expect(unlocked.isGateSatisfied == true)
        #expect(unlocked.trial == .none)
        #expect(finishTracker.finishedIDs == [101])

        // Stream subscriber receives the unlocked snapshot immediately.
        let streamedUnlocked = await iterator.next()
        #expect(streamedUnlocked == unlocked)
        #endif
    }

    @Test("active trial automatically emits .expired on customerInfoStream when deadline arrives")
    func liveTrialExpiryEmitsOnStream() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start)
        let gate = SleepGate()
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: start,
                originalAppVersion: "1.0"
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.kitaka.lifetime",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { clock.withLock { $0 } },
            sleep: { _ in try await gate.wait() }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let first = try #require(await iterator.next())
        try #require(first.trial.isActive == true)
        #expect(first.isGateSatisfied == true)

        // Advance past the 14-day trial window and release the expiry timer.
        try await gate.waitUntilSleeping()
        clock.withLock { $0 = start.addingTimeInterval(14 * 86_400 + 1) }
        await gate.release()

        let second = try #require(await iterator.next())
        #expect(second.trial.isExpired == true)
        #expect(second.isGateSatisfied == false)
    }

    @Test("clock rollback before trial start expires the trial rather than extending it")
    func trialClockRollbackProtection() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(installDate.addingTimeInterval(-30))  // Within default 60s skew
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "1.0"
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { clock.withLock { $0 } }
        )

        let withinSkew = try await service.customerInfo()
        #expect(withinSkew.trial.isActive == true)

        // Roll clock back 2 hours before install.
        clock.withLock { $0 = installDate.addingTimeInterval(-7_200) }
        let rolledBack = try await service.customerInfo()
        #expect(rolledBack.trial.isExpired == true)
        #expect(rolledBack.isGateSatisfied == false)
    }

    // MARK: - Trial anchoring modes

    @Test("AppTransaction unavailable with unreadable fallbackStore fails closed to .none")
    func appTransactionUnavailableFailsClosed() async throws {
        let store = InMemoryKeyValueStore()
        store.setUnreadable(true, for: .storeKitTrialStartDate)
        let backend = FakeStoreKitBackend(appTransaction: nil)
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .appTransaction(fallbackStore: store))
            ),
            backend: backend
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.trial == .none)
        #expect(snapshot.isGateSatisfied == false)
    }

    @Test("AppTransaction fallbackStore persists first launch and keeps earliest date once receipt arrives")
    func appTransactionFallbackStorePreservesEarliestDate() async throws {
        let day0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(day0)
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(appTransaction: nil)

        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { clock.withLock { $0 } }
        )

        let first = try await service.customerInfo()
        #expect(first.trial == .active(startedAt: day0, expiresAt: day0.addingTimeInterval(14 * 86_400)))
        #expect(kvStore.value(.storeKitTrialStartDate) == day0)

        // Even if AppTransaction later appears with an earlier original purchase
        // date, the earliest date wins so switching builds cannot extend the trial.
        let earlier = day0.addingTimeInterval(-5 * 86_400)
        await backend.setAppTransaction(
            StoreKitAppTransactionInfo(originalPurchaseDate: earlier, originalAppVersion: "1.0")
        )
        let restored = try await service.restorePurchases()
        #expect(restored.trial == .active(startedAt: earlier, expiresAt: earlier.addingTimeInterval(14 * 86_400)))
        #expect(kvStore.value(.storeKitTrialStartDate) == earlier)
    }

    @Test("Sandbox AppTransaction ignores synthetic 2013 purchase date and anchors to fallbackStore")
    func sandboxAppTransactionFallsBackToKeyValueStore() async throws {
        let now = Date(timeIntervalSince1970: 1_795_991_000)
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: StoreKitPaywallService.sandboxPlaceholderPurchaseDate,
                originalAppVersion: "1.0",
                environment: .sandbox
            )
        )

        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.gibbous.observatory",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isGateSatisfied == true)
        #expect(snapshot.isPaid == false)
        #expect(snapshot.trial == .active(startedAt: now, expiresAt: now.addingTimeInterval(14 * 86_400)))
        #expect(kvStore.value(.storeKitTrialStartDate) == now)
    }

    @Test("Previously persisted Sandbox 2013 placeholder date self-heals on upgrade")
    func poisonedSandboxDateInFallbackStoreSelfHeals() async throws {
        let now = Date(timeIntervalSince1970: 1_795_991_000)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(StoreKitPaywallService.sandboxPlaceholderPurchaseDate, for: .storeKitTrialStartDate)

        // Sandbox upgrade (TestFlight Build 4 -> Build 5) heals to `now`.
        let sandboxBackend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: StoreKitPaywallService.sandboxPlaceholderPurchaseDate,
                originalAppVersion: "1.0",
                environment: .sandbox
            )
        )
        let sandboxService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.gibbous.observatory",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: sandboxBackend,
            now: { now }
        )

        let healedSandbox = try await sandboxService.customerInfo()
        #expect(healedSandbox.trial == .active(startedAt: now, expiresAt: now.addingTimeInterval(14 * 86_400)))
        #expect(kvStore.value(.storeKitTrialStartDate) == now)

        // TestFlight-to-Production upgrade also heals to the real production receipt date.
        let prodStore = InMemoryKeyValueStore()
        _ = prodStore.setValue(StoreKitPaywallService.sandboxPlaceholderPurchaseDate, for: .storeKitTrialStartDate)
        let prodInstall = now.addingTimeInterval(-2 * 86_400)
        let prodBackend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: prodInstall,
                originalAppVersion: "1.0",
                environment: .production
            )
        )
        let prodService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.gibbous.observatory",
                trial: .days(14, anchor: .appTransaction(fallbackStore: prodStore))
            ),
            backend: prodBackend,
            now: { now }
        )

        let healedProd = try await prodService.customerInfo()
        #expect(
            healedProd.trial
                == .active(startedAt: prodInstall, expiresAt: prodInstall.addingTimeInterval(14 * 86_400))
        )
        #expect(prodStore.value(.storeKitTrialStartDate) == prodInstall)
    }

    @Test("keyValueStore anchor ignores older AppTransaction and fails closed when store is unwritable")
    func keyValueStoreAnchorAndLockedStore() async throws {
        let oldInstall = Date(timeIntervalSince1970: 1_600_000_000)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let kvStore = LockableStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: oldInstall,
                originalAppVersion: "1.0"
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(7, anchor: .keyValueStore(kvStore))
            ),
            backend: backend,
            now: { now }
        )

        // While store rejects writes (locked keychain), fail closed.
        kvStore.isLocked = true
        let locked = try await service.customerInfo()
        #expect(locked.trial == .none)
        #expect(locked.isGateSatisfied == false)

        // Once writable, anchors to `now` (ignoring oldInstall).
        kvStore.isLocked = false
        let active = try await service.customerInfo()
        #expect(active.trial == .active(startedAt: now, expiresAt: now.addingTimeInterval(7 * 86_400)))
    }

    // MARK: - Subscriptions & Native Introductory Offers

    @Test("active, expired, upgraded, revoked, and unverified transactions are handled strictly")
    func transactionFilteringRules() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                // Expired subscription -> ignored
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    purchaseDate: now.addingTimeInterval(-60 * 86_400),
                    expirationDate: now.addingTimeInterval(-1)
                ),
                // Upgraded subscription -> ignored
                StoreKitTransactionRecord(
                    id: 2,
                    productID: "com.example.monthly",
                    purchaseDate: now.addingTimeInterval(-10),
                    expirationDate: now.addingTimeInterval(30 * 86_400),
                    isUpgraded: true
                ),
                // Revoked lifetime -> ignored
                StoreKitTransactionRecord(
                    id: 3,
                    productID: "com.example.lifetime",
                    purchaseDate: now.addingTimeInterval(-10),
                    revocationDate: now.addingTimeInterval(-1)
                ),
                // Unverified lifetime -> ignored
                StoreKitTransactionRecord(
                    id: 4,
                    productID: "com.example.lifetime",
                    purchaseDate: now.addingTimeInterval(-10),
                    isVerified: false,
                    verificationFailureReason: "invalid signature"
                ),
                // Unconfigured product -> ignored
                StoreKitTransactionRecord(
                    id: 5,
                    productID: "com.example.other",
                    purchaseDate: now.addingTimeInterval(-10)
                ),
            ]
        )

        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.lifetime"]
            ),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot == EntitlementSnapshot())
    }

    @Test("active subscription with native StoreKit introductory free trial surfaces TrialStatus.active")
    func nativeIntroductoryFreeTrial() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let trialEnd = now.addingTimeInterval(7 * 86_400)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 10,
                    productID: "com.example.annual",
                    purchaseDate: now,
                    expirationDate: trialEnd,
                    isIntroductoryFreeTrial: true
                )
            ]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.annual"]),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == true)
        #expect(snapshot.hasPermanentLicense == false)
        #expect(snapshot.trial == .active(startedAt: now, expiresAt: trialEnd))
    }

    // MARK: - Grandfathering

    @Test("Grandfather grants permanent license and suppresses trial for earlier app versions")
    func grandfatheringGrantsPermanentLicense() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "1.9",
                originalPlatform: .macOS
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore)),
                grandfather: Grandfather(macOSVersionBefore: "1.10")
            ),
            backend: backend,
            now: { installDate }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.hasPermanentLicense == true)
        #expect(snapshot.isPaid == true)
        #expect(snapshot.trial == .none)
    }

    @Test("Grandfather does not grant access for equal or newer app versions")
    func grandfatheringRejectsEqualOrNewer() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "2.0",
                originalPlatform: .macOS
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(macOSVersionBefore: "2.0")
            ),
            backend: backend,
            now: { installDate }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.hasPermanentLicense == false)
    }

    // MARK: - Products, Purchases, & Errors

    @Test("products sorts by price ascending and classifies lifetime vs subscription")
    func productsLoadingAndSorting() async throws {
        let backend = FakeStoreKitBackend(
            products: [
                StoreKitProductMetadata(
                    id: "com.example.lifetime",
                    displayName: "Lifetime",
                    description: "Own forever",
                    displayPrice: "$29.99",
                    price: 29.99,
                    subscriptionPeriod: nil
                ),
                StoreKitProductMetadata(
                    id: "com.example.monthly",
                    displayName: "Monthly",
                    description: "Billed monthly",
                    displayPrice: "$2.99",
                    price: 2.99,
                    subscriptionPeriod: .init(unit: .month, value: 1)
                ),
                StoreKitProductMetadata(
                    id: "com.example.unconfigured",
                    displayName: "Other",
                    description: "Ignored",
                    displayPrice: "$0.99",
                    price: 0.99,
                    subscriptionPeriod: nil
                ),
            ]
        )

        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.lifetime"]
            ),
            backend: backend
        )

        let products = try await service.products()
        #expect(products.map(\.id) == ["com.example.monthly", "com.example.lifetime"])
        #expect(products[0].kind == .subscription)
        #expect(products[0].subscriptionPeriod == .init(unit: .month, value: 1))
        #expect(products[1].kind == .lifetime)
        #expect(products[1].subscriptionPeriod == nil)

        let single = try await service.product(for: "com.example.lifetime")
        #expect(single.displayPrice == "$29.99")

        await #expect(throws: StoreKitPaywallError.unconfiguredProduct("com.example.nope")) {
            _ = try await service.product(for: "com.example.nope")
        }
    }

    @Test("purchase handles pending, userCancelled, unconfigured, unverified, and unknown outcomes")
    func purchaseOutcomes() async throws {
        #if !os(visionOS)
        let backend = FakeStoreKitBackend()
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        await #expect(throws: StoreKitPaywallError.unconfiguredProduct("com.example.other")) {
            _ = try await service.purchase("com.example.other")
        }

        await backend.setNextPurchaseOutcome(.pending)
        #expect(try await service.purchase("com.example.life") == .pending)

        await backend.setNextPurchaseOutcome(.userCancelled)
        #expect(try await service.purchase("com.example.life") == .userCancelled)

        await backend.setNextPurchaseOutcome(.unknown)
        await #expect(throws: StoreKitPaywallError.unknownPurchaseResult) {
            _ = try await service.purchase("com.example.life")
        }

        let finishTracker = FinishTracker()
        let unverified = StoreKitTransactionRecord(
            id: 77,
            productID: "com.example.life",
            purchaseDate: Date(),
            isVerified: false,
            verificationFailureReason: "bad JWS",
            finish: { finishTracker.record(77) }
        )
        await backend.setNextPurchaseOutcome(.success(unverified))
        await #expect(
            throws: StoreKitPaywallError.unverifiedTransaction(
                productID: "com.example.life",
                reason: "bad JWS"
            )
        ) {
            _ = try await service.purchase("com.example.life")
        }
        #expect(finishTracker.finishedIDs.isEmpty, "unverified transactions must never be finished")
        #endif
    }

    // MARK: - Transaction.updates & Restore

    @Test("Transaction.updates finishes configured updates, handles refunds, and ignores unconfigured")
    func transactionUpdatesHandling() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend()
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        #expect(await iterator.next() == EntitlementSnapshot())

        let finishTracker = FinishTracker()

        // 1. Unconfigured product -> ignored and NOT finished.
        await backend.emitTransactionUpdate(
            StoreKitTransactionRecord(
                id: 1,
                productID: "com.example.consumable",
                purchaseDate: now,
                finish: { finishTracker.record(1) }
            )
        )

        // 2. Unverified configured product -> ignored and NOT finished.
        await backend.emitTransactionUpdate(
            StoreKitTransactionRecord(
                id: 2,
                productID: "com.example.life",
                purchaseDate: now,
                isVerified: false,
                verificationFailureReason: "tampered",
                finish: { finishTracker.record(2) }
            )
        )

        // 3. Verified configured purchase (e.g. Ask to Buy approval) -> finished & unlocks.
        let approved = StoreKitTransactionRecord(
            id: 3,
            productID: "com.example.life",
            purchaseDate: now,
            finish: { finishTracker.record(3) }
        )
        await backend.setEntitlements([approved])
        await backend.emitTransactionUpdate(approved)
        #expect(await iterator.next() == EntitlementSnapshot(hasPermanentLicense: true))

        // 4. Refund / revocation -> finished & revokes entitlement.
        let revoked = StoreKitTransactionRecord(
            id: 4,
            productID: "com.example.life",
            purchaseDate: now,
            revocationDate: now.addingTimeInterval(60),
            finish: { finishTracker.record(4) }
        )
        await backend.setEntitlements([revoked])
        await backend.emitTransactionUpdate(revoked)
        #expect(await iterator.next() == EntitlementSnapshot())

        #expect(finishTracker.finishedIDs == [3, 4])
    }

    @Test("restorePurchases calls sync and broadcasts refreshed entitlement")
    func restorePurchasesSyncsAndBroadcasts() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend()
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        #expect(await iterator.next() == EntitlementSnapshot())

        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 9,
                productID: "com.example.life",
                purchaseDate: now
            )
        ])

        let restored = try await service.restorePurchases()
        #expect(await backend.syncCount == 1)
        #expect(restored == EntitlementSnapshot(hasPermanentLicense: true))
        #expect(await iterator.next() == restored)
    }

    @Test("cancelling streams immediately does not leak and deinit terminates active streams")
    func streamLifecycleAndDeinit() async throws {
        let backend = FakeStoreKitBackend()
        var service: StoreKitPaywallService? = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        for _ in 0..<20 {
            _ = service?.customerInfoStream()
        }

        let stream = try #require(service?.customerInfoStream())
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == EntitlementSnapshot())

        service = nil
        #expect(await iterator.next() == nil)
    }

    // MARK: - End-to-end integration with PaywallController + ResilientPaywallService

    @Test("integrates with ResilientPaywallService and PaywallController across trial, purchase, and offline relaunch")
    @MainActor
    func fullStackIntegration() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(installDate.addingTimeInterval(2 * 86_400))
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "1.0"
            )
        )
        let storeKit = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.heirloomlogic.gibbous.lifetime",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: backend,
            now: { clock.withLock { $0 } }
        )
        let resilient = ResilientPaywallService(
            base: storeKit,
            store: kvStore,
            now: { clock.withLock { $0 } }
        )

        let controller = PaywallController(service: resilient, openURL: { _ in })

        // 1. Refresh during trial.
        await controller.refresh()
        #expect(controller.isGateSatisfied == true)
        #expect(controller.isPaid == false)
        #expect(controller.trial.isActive == true)

        // 2. Purchase lifetime unlock through StoreKitPaywallService.
        #if !os(visionOS)
        let tx = StoreKitTransactionRecord(
            id: 500,
            productID: "com.heirloomlogic.gibbous.lifetime",
            purchaseDate: clock.withLock { $0 }
        )
        await backend.setEntitlements([tx])
        await backend.setNextPurchaseOutcome(.success(tx))
        let purchaseResult = try await storeKit.purchase("com.heirloomlogic.gibbous.lifetime")
        guard case .purchased = purchaseResult else {
            Issue.record("Expected purchased result")
            return
        }

        // 3. Refresh persists permanent license in ResilientPaywallService cache.
        await controller.refresh()
        #expect(controller.hasPermanentLicense == true)
        #expect(controller.isPaid == true)
        #expect(controller.trial == .none)
        #expect(kvStore.value(.lastKnownEntitlement)?.hasPermanentLicense == true)
        #endif
    }

    // MARK: - Hardening coverage

    @Test("sandbox and Xcode receipts never qualify for Grandfather")
    func nonProductionReceiptsRejectedForGrandfather() async throws {
        for environment in [StoreKitAppEnvironment.sandbox, .xcode] {
            let backend = FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
                    originalAppVersion: "1.0",
                    environment: environment,
                    originalPlatform: .macOS
                )
            )
            let service = StoreKitPaywallService(
                configuration: .lifetime(
                    productID: "com.example.life",
                    grandfather: Grandfather(macOSVersionBefore: "2.0")
                ),
                backend: backend
            )
            let snapshot = try await service.customerInfo()
            #expect(snapshot.hasPermanentLicense == false)
            #expect(snapshot.isPaid == false)
        }

        let prodBackend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .macOS
            )
        )
        let prodService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(macOSVersionBefore: "2.0")
            ),
            backend: prodBackend
        )
        let prodSnapshot = try await prodService.customerInfo()
        #expect(prodSnapshot.hasPermanentLicense == true)
        #expect(prodSnapshot.isPaid == true)
    }

    @Test("billing grace period grants isPro and sets isInBillingGracePeriod before renewal")
    func billingGracePeriodGrantsPro() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "group.pro",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            gracePeriodProductIDs: ["com.example.monthly"],
            gracePeriodGroupIDs: ["group.pro"]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == true)
        #expect(snapshot.isInBillingGracePeriod == true)
        #expect(snapshot.isPaid == true)
        #expect(snapshot.isGateSatisfied == true)
        #expect(await backend.gracePeriodCheckCount == 1)
        #expect(await backend.lastGracePeriodGroupIDs == ["group.pro"])
        #expect(await backend.productsCallCount == 0)
    }

    @Test("products and product(for:) forward currencyCode, introductoryOffer, and eligibility")
    func productForwardsCurrencyAndIntroductoryOffer() async throws {
        let offer = StoreKitProduct.IntroductoryOffer(
            paymentMode: .freeTrial,
            displayPrice: "$0.00",
            price: 0,
            period: .init(unit: .day, value: 7),
            periodCount: 1
        )
        let metadata = StoreKitProductMetadata(
            id: "com.example.annual",
            displayName: "Annual Pro",
            description: "Full access for one year",
            displayPrice: "$29.99",
            price: Decimal(string: "29.99")!,
            currencyCode: "USD",
            subscriptionPeriod: .init(unit: .year, value: 1),
            introductoryOffer: offer,
            isEligibleForIntroductoryOffer: true
        )
        let backend = FakeStoreKitBackend(products: [metadata])
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.annual"]),
            backend: backend
        )

        let listed = try await service.products()
        #expect(listed.count == 1)
        #expect(listed.first?.currencyCode == "USD")
        #expect(listed.first?.introductoryOffer == offer)
        #expect(listed.first?.isEligibleForIntroductoryOffer == true)

        let single = try await service.product(for: "com.example.annual")
        #expect(single.currencyCode == "USD")
        #expect(single.introductoryOffer == offer)
        #expect(single.isEligibleForIntroductoryOffer == true)
    }

    @Test("startListening keeps Transaction.updates active across subscriber disconnects")
    func startListeningSurvivesSubscriberDisconnect() async throws {
        let backend = FakeStoreKitBackend()
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )
        await service.startListening()

        // Connect and disconnect a short-lived subscriber inside its own Task so ARC
        // releases the temporary AsyncStream immediately on completion.
        let subscriber = Task {
            var iterator = service.customerInfoStream().makeAsyncIterator()
            return await iterator.next()
        }
        _ = await subscriber.value
        try await waitForCondition { await service.activeContinuationCount == 0 }

        // Deliver a transaction while zero stream subscribers are attached;
        // explicit listening keeps the listener alive and finishes it.
        let finished = FinishTracker()
        let finishGate = SleepGate()
        await backend.emitTransactionUpdate(
            StoreKitTransactionRecord(
                id: 77,
                productID: "com.example.life",
                purchaseDate: Date(),
                finish: {
                    finished.record(77)
                    await finishGate.release()
                }
            )
        )

        try await finishGate.wait(timeout: .seconds(10))
        #expect(finished.finishedIDs == [77])
    }

    @Test("Keychain unreadable state does not overwrite persisted trial start date")
    func unreadableKeychainPreservesTrialStartDate() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(installDate.addingTimeInterval(2 * 86_400))
        let lockable = LockableStore()
        lockable.setValue(installDate, for: .storeKitTrialStartDate)
        lockable.isLocked = true

        let backend = FakeStoreKitBackend(appTransaction: nil)
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(lockable))
            ),
            backend: backend,
            now: { clock.withLock { $0 } }
        )

        let locked = try await service.customerInfo()
        #expect(locked.trial == .none)

        // Unlock on Day 30 (still retains Day 0 installDate -> expired rather
        // than overwritten with Day 2!).
        lockable.isLocked = false
        #expect(lockable.value(.storeKitTrialStartDate) == installDate)
        clock.withLock { $0 = installDate.addingTimeInterval(20 * 86_400) }
        let unlocked = try await service.customerInfo()
        #expect(unlocked.trial == .expired(endedAt: installDate.addingTimeInterval(14 * 86_400)))
    }

    @Test("storeKitTrialLastSeenDate high-water mark detects mid-trial clock rollback")
    func lastSeenHighWaterMarkDetectsRollback() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(installDate.addingTimeInterval(5 * 86_400))  // Day 5
        let store = InMemoryKeyValueStore()
        store.setValue(installDate, for: .storeKitTrialStartDate)

        let service1 = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(store))
            ),
            backend: FakeStoreKitBackend(appTransaction: nil),
            now: { clock.withLock { $0 } }
        )
        let day5 = try await service1.customerInfo()
        #expect(day5.trial.isActive == true)
        #expect(store.value(.storeKitTrialLastSeenDate) == installDate.addingTimeInterval(5 * 86_400))

        // Rewind device clock to Day 2 in a fresh launch (still after startedAt!).
        clock.withLock { $0 = installDate.addingTimeInterval(2 * 86_400) }
        let service2 = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(store))
            ),
            backend: FakeStoreKitBackend(appTransaction: nil),
            now: { clock.withLock { $0 } }
        )
        let rolledBack = try await service2.customerInfo()
        #expect(rolledBack.trial.isExpired == true)
        #expect(rolledBack.isGateSatisfied == false)
    }

    @Test("slow earlier evaluation cannot overwrite newer restore broadcast")
    func evaluationGenerationPreventsStaleBroadcastOverwrite() async throws {
        let gate = SleepGate()
        let firstCallBlocked = Mutex(false)
        let backend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let shouldWait = firstCallBlocked.withLock { blocked -> Bool in
                    guard !blocked else { return false }
                    blocked = true
                    return true
                }
                if shouldWait {
                    try? await gate.wait()
                }
            }
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        try await gate.waitUntilSleeping()
        // Wait briefly so the slow stream registration evaluation is suspended;
        // meanwhile simulate an immediate purchase / restore completion.
        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 99,
                productID: "com.example.life",
                purchaseDate: Date()
            )
        ])
        let restored = try await service.restorePurchases()
        #expect(restored.hasPermanentLicense == true)

        await gate.release()
        let firstStreamSnapshot = try #require(await iterator.next())
        // Even after the slow registration unblocks, lastBroadcast stayed
        // permanent rather than being overwritten by the stale empty read.
        #expect(firstStreamSnapshot.hasPermanentLicense == true)
    }

    @Test("re-evaluating active trial before expiry keeps existing expiry sleep task")
    func nonRedundantTrialExpiryReschedule() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start.addingTimeInterval(86_400))
        let sleepStarts = Mutex(0)
        let gate = SleepGate()
        let kvStore = InMemoryKeyValueStore()

        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .appTransaction(fallbackStore: kvStore))
            ),
            backend: FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: start,
                    originalAppVersion: "1.0"
                )
            ),
            now: { clock.withLock { $0 } },
            sleep: { _ in
                sleepStarts.withLock { $0 += 1 }
                try await gate.wait()
            }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        _ = await iterator.next()
        try await gate.waitUntilSleeping()
        #expect(sleepStarts.withLock { $0 } == 1)
        let taskIDBefore = try #require(await service.currentTrialExpiryTaskID)

        // Calling customerInfo() while the deadline is unchanged should not
        // cancel and restart the expiry sleep task.
        _ = try await service.customerInfo()
        #expect(await service.currentTrialExpiryTaskID == taskIDBefore)
        #expect(sleepStarts.withLock { $0 } == 1)

        let expectedExpiry = start.addingTimeInterval(14 * 86_400)
        clock.withLock { $0 = expectedExpiry.addingTimeInterval(1) }
        await gate.release()
        let expired = try #require(await iterator.next())
        #expect(expired.trial == .expired(endedAt: expectedExpiry))
        #expect(sleepStarts.withLock { $0 } == 1)
    }

    @Test(".storeKitPaywallService environment modifier compiles")
    @MainActor
    func storeKitPaywallServiceEnvironmentModifier() {
        let service = StoreKitPaywallService {
            Lifetime("com.example.life")
        }
        _ = Color.clear.storeKitPaywallService(service)
    }

    @Test("StoreKitPaywallService.mock returns configured snapshot and products")
    func mockFactoryReturnsConfiguredSnapshotAndProducts() async throws {
        let product = StoreKitProduct(
            id: "com.example.pro.monthly",
            displayName: "Monthly Pro",
            description: "All features",
            displayPrice: "$4.99",
            price: Decimal(string: "4.99")!,
            kind: .subscription,
            currencyCode: "USD",
            subscriptionPeriod: .init(unit: .month, value: 1),
            isEligibleForIntroductoryOffer: true
        )
        let mock = StoreKitPaywallService.mock(
            configuration: .subscriptions(productIDs: ["com.example.pro.monthly"]),
            products: [product],
            isInBillingGracePeriod: true
        )

        let info = try await mock.customerInfo()
        #expect(info.isPro == true)
        #expect(info.isInBillingGracePeriod == true)

        let catalog = try await mock.products()
        #expect(catalog == [product])
        let fetched = try await mock.product(for: product.id)
        #expect(fetched == product)

        var stream = mock.customerInfoStream().makeAsyncIterator()
        #expect(await stream.next() == info)

        #if !os(visionOS)
        let purchaseResult = try await mock.purchase(product)
        #expect(purchaseResult == .purchased(info))
        #endif
    }

    @Test("free user with no expired subscription group skips billing grace period and product catalog lookups")
    func freeUserSkipsGracePeriodAndProductCatalogLookups() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 2,
                    productID: "com.example.monthly",
                    subscriptionGroupID: nil,
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            gracePeriodProductIDs: ["com.example.monthly"],
            gracePeriodGroupIDs: ["group.pro"]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot == EntitlementSnapshot())
        #expect(await backend.gracePeriodCheckCount == 0)
        #expect(await backend.productsCallCount == 0)
    }

    @Test("paid subscription suppresses concurrent introductory trial status")
    func payingSubscriptionSuppressesConcurrentIntroTrial() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.annual",
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(365 * 86_400),
                    isIntroductoryFreeTrial: false
                ),
                StoreKitTransactionRecord(
                    id: 2,
                    productID: "com.example.monthly",
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(7 * 86_400),
                    isIntroductoryFreeTrial: true
                ),
            ]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly", "com.example.annual"]),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == true)
        #expect(snapshot.isPaid == true)
        #expect(snapshot.trial == .none)
    }

    @Test("customerInfo generation race without active stream subscriber prefers newer committed snapshot")
    func customerInfoRaceWithoutStreamSubscriberPrefersNewerGeneration() async throws {
        let gate = SleepGate()
        let firstCallBlocked = Mutex(false)
        let backend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let shouldWait = firstCallBlocked.withLock { blocked -> Bool in
                    guard !blocked else { return false }
                    blocked = true
                    return true
                }
                if shouldWait {
                    try? await gate.wait()
                }
            }
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        let staleTask = Task { try await service.customerInfo() }
        defer {
            staleTask.cancel()
            Task { await gate.release() }
        }
        try await gate.waitUntilSleeping()

        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 77,
                productID: "com.example.life",
                purchaseDate: Date()
            )
        ])
        let restored = try await service.restorePurchases()
        #expect(restored.hasPermanentLicense == true)

        await gate.release()
        let staleResult = try await staleTask.value
        #expect(staleResult.hasPermanentLicense == true)
    }

    @Test("unreadable trial last-seen timestamp fails closed in a single lookup")
    func unreadableTrialLastSeenDateFailsClosedInSingleLookup() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let store = LockableStore()
        store.setValue(start, for: .storeKitTrialStartDate)
        store.setUnreadable(true, for: KVKey<Date>.storeKitTrialLastSeenDate.name)

        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(store))
            ),
            backend: FakeStoreKitBackend(),
            now: { start.addingTimeInterval(86_400) }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.trial == .none)
        #expect(snapshot.isGateSatisfied == false)
        #expect(store.lookupCount(for: KVKey<Date>.storeKitTrialLastSeenDate.name) == 1)
    }

    @Test("mock rejects unconfigured product and broadcasts mock purchase updates")
    func mockThrowsUnconfiguredProductAndBroadcastsPurchase() async throws {
        let product = StoreKitProduct(
            id: "com.example.pro.monthly",
            displayName: "Monthly Pro",
            description: "All features",
            displayPrice: "$4.99",
            price: Decimal(string: "4.99")!,
            kind: .subscription,
            currencyCode: "USD",
            subscriptionPeriod: .init(unit: .month, value: 1)
        )
        let mock = StoreKitPaywallService.mock(
            configuration: .subscriptions(productIDs: ["com.example.pro.monthly"]),
            products: [product],
            isInBillingGracePeriod: true
        )

        await #expect(throws: StoreKitPaywallError.unconfiguredProduct("com.example.other")) {
            _ = try await mock.product(for: "com.example.other")
        }

        #if !os(visionOS)
        var stream = mock.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await stream.next())
        #expect(initial.isInBillingGracePeriod == true)

        let purchaseResult = try await mock.purchase(product)
        #expect(purchaseResult == .purchased(initial))
        let streamedAfterPurchase = try #require(await stream.next())
        #expect(streamedAfterPurchase == initial)
        #endif
    }

    @Test("Universal Purchase Grandfather checks AppTransaction.originalPlatform at runtime")
    func universalPurchaseGrandfatheringSelectsOriginalPlatformCutoff() async throws {
        let rule = Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
        let config = StoreKitPaywallConfiguration.lifetime(
            productID: "com.example.life",
            grandfather: rule
        )
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)

        // Post-cutoff macOS buyer ("2.0") installing on iOS must NOT be compared
        // against iOS build cutoff "100" (where "2.0" < "100" would wrongly match).
        let macNewBuyer = StoreKitPaywallService(
            configuration: config,
            backend: FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: installDate,
                    originalAppVersion: "2.0",
                    environment: .production,
                    originalPlatform: .macOS
                )
            )
        )
        let macNewSnapshot = try await macNewBuyer.customerInfo()
        #expect(macNewSnapshot.hasPermanentLicense == false)

        // Legacy iOS buyer ("42") installing on macOS must compare against iOS cutoff "100".
        let iosLegacyBuyer = StoreKitPaywallService(
            configuration: config,
            backend: FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: installDate,
                    originalAppVersion: "42",
                    environment: .production,
                    originalPlatform: .iOS
                )
            )
        )
        let iosLegacySnapshot = try await iosLegacyBuyer.customerInfo()
        #expect(iosLegacySnapshot.hasPermanentLicense == true)

        // Post-cutoff iOS buyer ("105") is not grandfathered.
        let iosNewBuyer = StoreKitPaywallService(
            configuration: config,
            backend: FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: installDate,
                    originalAppVersion: "105",
                    environment: .production,
                    originalPlatform: .iOS
                )
            )
        )
        let iosNewSnapshot = try await iosNewBuyer.customerInfo()
        #expect(iosNewSnapshot.hasPermanentLicense == false)
    }

    @Test("offline billing grace period error throws so ResilientPaywallService preserves its cache")
    func offlineGracePeriodErrorPreservesResilientCache() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "group.pro",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            gracePeriodGroupIDs: ["group.pro"]
        )
        let storeKit = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )
        let resilient = ResilientPaywallService(
            base: storeKit,
            store: kvStore,
            maxAttempts: 1,
            now: { now }
        )

        // Online first: populates Keychain cache with grace-period Pro entitlement.
        let online = try await resilient.customerInfo()
        #expect(online.isPro == true)
        #expect(online.isInBillingGracePeriod == true)

        // Go offline: SubscriptionInfo.status fails.
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        await #expect(throws: URLError.self) {
            _ = try await storeKit.customerInfo()
        }

        // ResilientPaywallService falls back to cache and does NOT overwrite it with free.
        let offline = try await resilient.customerInfo()
        #expect(offline.isPro == true)
        #expect(offline.isInBillingGracePeriod == true)
        #expect(offline.source == .cache)
        #expect(kvStore.value(.lastKnownEntitlement)?.isPro == true)
        #expect(kvStore.value(.lastKnownEntitlement)?.isInBillingGracePeriod == true)

        var stream = resilient.customerInfoStream().makeAsyncIterator()
        let seed = try #require(await stream.next())
        #expect(seed.source == .cacheSeed)
        #expect(seed.isPro == true)
        #expect(seed.isInBillingGracePeriod == true)
    }

    @Test("subscriptionStatusUpdates broadcasts live transitions into and out of billing grace period")
    func subscriptionStatusUpdatesBroadcastsGraceTransitions() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "group.pro",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first.isPro == false)
        #expect(first.isInBillingGracePeriod == false)

        await backend.setGracePeriodGroupIDs(["group.pro"])
        await backend.emitSubscriptionStatusUpdate()
        let inGrace = try #require(await iterator.next())
        #expect(inGrace.isPro == true)
        #expect(inGrace.isInBillingGracePeriod == true)

        await backend.setGracePeriodGroupIDs([])
        await backend.emitSubscriptionStatusUpdate()
        let expired = try #require(await iterator.next())
        #expect(expired.isPro == false)
        #expect(expired.isInBillingGracePeriod == false)
    }

    @Test("active intro trial in one group does not mask paid billing grace period in another group")
    func multiGroupIntroTrialDoesNotMaskGracePeriod() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.trial_tier",
                    subscriptionGroupID: "group.trial",
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(7 * 86_400),
                    isIntroductoryFreeTrial: true
                ),
                StoreKitTransactionRecord(
                    id: 2,
                    productID: "com.example.paid_tier",
                    subscriptionGroupID: "group.paid",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60),
                    isIntroductoryFreeTrial: false
                ),
            ],
            gracePeriodGroupIDs: ["group.paid"]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.trial_tier", "com.example.paid_tier"]),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == true)
        #expect(snapshot.isInBillingGracePeriod == true)
        #expect(snapshot.isPaid == true)
        #expect(snapshot.trial == .none)
    }

    @Test("mock with past-deadline active trial yields once without spinning expiry refreshes")
    func mockActiveTrialStreamDoesNotSpin() async throws {
        let pastStart = Date(timeIntervalSince1970: 1_000)
        let pastEnd = Date(timeIntervalSince1970: 2_000)
        let snapshot = EntitlementSnapshot(
            isPro: false,
            hasPermanentLicense: false,
            trial: .active(startedAt: pastStart, expiresAt: pastEnd),
            source: .live
        )
        let nowCalls = Mutex(0)
        let sleepCalls = Mutex(0)
        let behavior = StoreKitMockBehavior(products: [], snapshot: snapshot)
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: FakeStoreKitBackend(),
            mockBehavior: behavior,
            now: {
                nowCalls.withLock { $0 += 1 }
                return Date()
            },
            sleep: { _ in
                sleepCalls.withLock { $0 += 1 }
            }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first == snapshot)
        #expect(await service.activeContinuationCount == 1)
        #expect(await service.hasScheduledTrialExpiryTask == false)
        #expect(nowCalls.withLock { $0 } == 0)
        #expect(sleepCalls.withLock { $0 } == 0)
        withExtendedLifetime(iterator) {}

        let futureStart = Date(timeIntervalSinceNow: -60)
        let futureEnd = Date(timeIntervalSinceNow: 3_600)
        let futureSnapshot = EntitlementSnapshot(
            isPro: false,
            hasPermanentLicense: false,
            trial: .active(startedAt: futureStart, expiresAt: futureEnd),
            source: .live
        )
        let futureNowCalls = Mutex(0)
        let futureSleepCalls = Mutex(0)
        let futureService = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: FakeStoreKitBackend(),
            mockBehavior: StoreKitMockBehavior(products: [], snapshot: futureSnapshot),
            now: {
                futureNowCalls.withLock { $0 += 1 }
                return Date()
            },
            sleep: { _ in
                futureSleepCalls.withLock { $0 += 1 }
            }
        )
        var futureIter = futureService.customerInfoStream().makeAsyncIterator()
        let futureFirst = try #require(await futureIter.next())
        #expect(futureFirst == futureSnapshot)
        #expect(await futureService.activeContinuationCount == 1)
        #expect(await futureService.hasScheduledTrialExpiryTask == false)
        #expect(futureNowCalls.withLock { $0 } == 0)
        #expect(futureSleepCalls.withLock { $0 } == 0)
        withExtendedLifetime(futureIter) {}

        let publicMock = StoreKitPaywallService.mock(
            trial: .active(startedAt: pastStart, expiresAt: pastEnd)
        )
        var publicIter = publicMock.customerInfoStream().makeAsyncIterator()
        let publicFirst = try #require(await publicIter.next())
        #expect(publicFirst == snapshot)
        #expect(await publicMock.activeContinuationCount == 1)
        #expect(await publicMock.hasScheduledTrialExpiryTask == false)
        withExtendedLifetime(publicIter) {}
    }

    @Test("multicast customerInfoStream notifies existing subscribers on later registration and avoids duplicates")
    func multicastStreamNotifiesAllSubscribersWithoutDuplicates() async throws {
        let backend = FakeStoreKitBackend()
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        var iter1 = service.customerInfoStream().makeAsyncIterator()
        let first1 = try #require(await iter1.next())
        #expect(first1.hasPermanentLicense == false)

        // Entitlements flip before a second subscriber connects.
        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 88,
                productID: "com.example.life",
                purchaseDate: Date()
            )
        ])

        var iter2 = service.customerInfoStream().makeAsyncIterator()
        let first2 = try #require(await iter2.next())
        let updated1 = try #require(await iter1.next())
        #expect(first2.hasPermanentLicense == true)
        #expect(updated1.hasPermanentLicense == true)

        // Concurrent broadcast during a suspended third subscriber registration
        // must deliver the snapshot to subscriber 3 once, not twice.
        let gate = SleepGate()
        let blockedRegistration = Mutex(false)
        let gatedBackend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let shouldBlock = blockedRegistration.withLock { blocked -> Bool in
                    guard !blocked else { return false }
                    blocked = true
                    return true
                }
                if shouldBlock {
                    try? await gate.wait()
                }
            }
        )
        let gatedService = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: gatedBackend
        )
        let receivedSnapshots = Mutex<[EntitlementSnapshot]>([])
        let (firstSignal, firstSignalCont) = AsyncStream<Void>.makeStream()
        let (secondSignal, secondSignalCont) = AsyncStream<Void>.makeStream()
        defer {
            firstSignalCont.finish()
            secondSignalCont.finish()
            Task { await gate.release() }
        }
        let streamTask = Task {
            for await snapshot in gatedService.customerInfoStream() {
                let count = receivedSnapshots.withLock { list -> Int in
                    list.append(snapshot)
                    return list.count
                }
                if count == 1 {
                    firstSignalCont.yield(())
                }
                if !snapshot.hasPermanentLicense {
                    secondSignalCont.yield(())
                }
            }
        }
        defer { streamTask.cancel() }
        try await gate.waitUntilSleeping()

        let tx = StoreKitTransactionRecord(id: 99, productID: "com.example.life", purchaseDate: Date())
        await gatedBackend.setEntitlements([tx])
        let restored = try await gatedService.restorePurchases()
        #expect(restored.hasPermanentLicense == true)

        await gate.release()
        try await awaitSignal(firstSignal)
        await gatedBackend.setEntitlements([])
        _ = try await gatedService.restorePurchases()
        try await awaitSignal(secondSignal)
        streamTask.cancel()
        await streamTask.value
        firstSignalCont.finish()
        secondSignalCont.finish()

        let snapshots = receivedSnapshots.withLock { $0 }
        #expect(snapshots.map(\.hasPermanentLicense) == [true, false])
    }

    @Test("concurrent customerInfo during lagging purchase preserves newly purchased entitlement")
    func concurrentCustomerInfoDuringPurchasePreservesEntitlement() async throws {
        #if !os(visionOS)
        let gate = SleepGate()
        let blockedFirstEval = Mutex(false)
        let tx = StoreKitTransactionRecord(
            id: 501,
            productID: "com.example.life",
            purchaseDate: Date()
        )
        let backend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let shouldBlock = blockedFirstEval.withLock { blocked -> Bool in
                    guard !blocked else { return false }
                    blocked = true
                    return true
                }
                if shouldBlock {
                    try? await gate.wait()
                }
            }
        )
        await backend.setNextPurchaseOutcome(.success(tx))
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        let purchaseTask = Task { try await service.purchase("com.example.life") }
        defer {
            purchaseTask.cancel()
            Task { await gate.release() }
        }
        try await gate.waitUntilSleeping()

        // Concurrent read completes while purchase evaluation is suspended and
        // while `backend.currentEntitlements()` still returns `[]`.
        let concurrent = try await service.customerInfo()
        #expect(concurrent.hasPermanentLicense == true)

        await gate.release()
        let result = try await purchaseTask.value
        guard case .purchased(let purchased) = result else {
            Issue.record("Expected .purchased, got \(result)")
            return
        }
        #expect(purchased.hasPermanentLicense == true)
        #endif
    }

    @Test("zero-duration trial evaluates as expired even under minor backward clock skew")
    func zeroDurationTrialNeverActiveUnderSkew() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        _ = store.setValue(start, for: .storeKitTrialStartDate)
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(0, anchor: .keyValueStore(store))
            ),
            backend: FakeStoreKitBackend(),
            now: { start.addingTimeInterval(-10) }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.trial == .expired(endedAt: start))
        #expect(snapshot.isGateSatisfied == false)
    }

    @Test("offline stream does not replay stale lastBroadcast and clearCache wipes cached state")
    func offlineStreamDoesNotReplayStaleLastBroadcastAndClearCacheResetsState() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start)
        let kvStore = InMemoryKeyValueStore()
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 10,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: start,
                    expirationDate: start.addingTimeInterval(3_600)
                )
            ]
        )
        let storeKit = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { clock.withLock { $0 } }
        )
        let resilient = ResilientPaywallService(
            base: storeKit,
            store: kvStore,
            maxAttempts: 1,
            maxCacheAge: .seconds(60),
            now: { clock.withLock { $0 } }
        )

        let initial = try await resilient.customerInfo()
        #expect(initial.isPro == true)
        #expect(kvStore.value(.lastKnownEntitlement)?.cachedAt == start)

        // Populate storeKit.lastBroadcast via an online subscriber so offline stream attachment
        // exercises a genuinely non-nil lastBroadcast.
        let (seededSignal, seededSignalCont) = AsyncStream<Void>.makeStream()
        defer { seededSignalCont.finish() }
        let seedTask = Task {
            for await snapshot in storeKit.customerInfoStream() where snapshot.isPro {
                seededSignalCont.yield(())
                break
            }
        }
        defer { seedTask.cancel() }
        try await awaitSignal(seededSignal)
        await seedTask.value
        try await waitForCondition { await storeKit.activeContinuationCount == 0 }
        #expect(await storeKit.hasLastBroadcast == true)

        // Subscription expires and cache exceeds maxCacheAge while device goes offline.
        clock.withLock { $0 = start.addingTimeInterval(4_000) }
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))

        let received = Mutex<[EntitlementSnapshot]>([])
        let (onlineSentinel, onlineSentinelCont) = AsyncStream<Void>.makeStream()
        defer { onlineSentinelCont.finish() }
        let streamTask = Task {
            for await snapshot in resilient.customerInfoStream() {
                received.withLock { $0.append(snapshot) }
                if !snapshot.isPro {
                    onlineSentinelCont.yield(())
                }
            }
        }
        defer { streamTask.cancel() }
        try await waitForCondition { await storeKit.activeContinuationCount > 0 }
        #expect(await backend.gracePeriodCheckCount > 0)
        #expect(kvStore.value(.lastKnownEntitlement)?.cachedAt == start)

        // Bring backend online and emit a live expired snapshot as a deterministic sentinel;
        // if stale lastBroadcast or cacheSeed had been replayed while offline, it would precede false.
        await backend.setGracePeriodError(nil)
        let online = try await storeKit.customerInfo()
        #expect(online.isPro == false)
        try await awaitSignal(onlineSentinel)
        streamTask.cancel()
        await streamTask.value

        #expect(received.withLock { $0 }.map(\.isPro) == [false])

        // Verify .paywall(.reset) invokes clearCache(), clearing lastBroadcast and latestCommittedSnapshot.
        let resetBackend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 11,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: start,
                    expirationDate: start.addingTimeInterval(3_600)
                )
            ],
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: start,
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .iOS
            )
        )
        let resetService = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.life"],
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: resetBackend,
            now: { clock.withLock { $0 } }
        )
        clock.withLock { $0 = start.addingTimeInterval(10) }
        let (userASeeded, userASeededCont) = AsyncStream<Void>.makeStream()
        defer { userASeededCont.finish() }
        let userASeedTask = Task<EntitlementSnapshot?, Never> {
            for await snapshot in resetService.customerInfoStream() {
                userASeededCont.yield(())
                return snapshot
            }
            return nil
        }
        defer { userASeedTask.cancel() }
        try await awaitSignal(userASeeded)
        let userA = try #require(await userASeedTask.value)
        #expect(userA.hasPermanentLicense == true)
        try await waitForCondition { await resetService.activeContinuationCount == 0 }
        #expect(await resetService.hasLastBroadcast == true)

        // Switch underlying receipt to a non-grandfathered account with an expired subscription.
        await resetBackend.setAppTransaction(
            StoreKitAppTransactionInfo(
                originalPurchaseDate: start,
                originalAppVersion: "5.0",
                environment: .production,
                originalPlatform: .iOS
            )
        )
        await MainActor.run {
            let controller = PaywallController(service: resetService, openURL: { _ in })
            controller.reset()
        }

        // Offline after reset: lastBroadcast was wiped, so stream yields nothing.
        clock.withLock { $0 = start.addingTimeInterval(4_000) }
        await resetBackend.setGracePeriodError(URLError(.notConnectedToInternet))
        let postResetReceived = Mutex<[EntitlementSnapshot]>([])
        let (postResetSentinel, postResetSentinelCont) = AsyncStream<Void>.makeStream()
        defer { postResetSentinelCont.finish() }
        let postResetTask = Task {
            for await snapshot in resetService.customerInfoStream() {
                postResetReceived.withLock { $0.append(snapshot) }
                if !snapshot.hasPermanentLicense {
                    postResetSentinelCont.yield(())
                }
            }
        }
        defer { postResetTask.cancel() }
        try await waitForCondition { await resetService.activeContinuationCount > 0 }
        #expect(await resetService.hasLastBroadcast == false)

        // Online after reset: lastBroadcast and latestCommittedSnapshot were wiped, so User B ("5.0")
        // is evaluated fresh and delivered as the first snapshot without any stale User A replay ahead of it.
        await resetBackend.setGracePeriodError(nil)
        let userB = try await resetService.customerInfo()
        #expect(userB.hasPermanentLicense == false)
        try await awaitSignal(postResetSentinel)
        postResetTask.cancel()
        await postResetTask.value
        #expect(postResetReceived.withLock { $0 }.map(\.hasPermanentLicense) == [false])
    }

    @Test("reverse completion order (purchase finishes before concurrent customerInfo resumes) preserves entitlement")
    func reverseCompletionOrderPurchaseBeforeConcurrentReadPreservesEntitlement() async throws {
        #if !os(visionOS)
        let purchaseGate = SleepGate()
        let readGate = SleepGate()
        let callCount = Mutex(0)
        let tx = StoreKitTransactionRecord(
            id: 601,
            productID: "com.example.life",
            purchaseDate: Date()
        )
        let backend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let index = callCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 2 {
                    try? await purchaseGate.wait()
                } else if index == 3 {
                    try? await readGate.wait()
                }
            }
        )
        await backend.setNextPurchaseOutcome(.success(tx))
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let initialFree = try #require(await iterator.next())
        #expect(initialFree.hasPermanentLicense == false)

        // G1 (`purchase`) enters `evaluateSnapshot` next and pauses at `purchaseGate`.
        let purchaseTask = Task { try await service.purchase("com.example.life") }
        defer {
            purchaseTask.cancel()
            Task { await purchaseGate.release() }
        }
        try await purchaseGate.waitUntilSleeping()

        // G2 (`customerInfo`) enters `evaluateSnapshot` after G1 (`G2 > G1`) and pauses at
        // `readGate` while `backend.currentEntitlements()` will still return `[]`.
        let readTask = Task { try await service.customerInfo() }
        defer {
            readTask.cancel()
            Task { await readGate.release() }
        }
        try await readGate.waitUntilSleeping()

        // Let G1 complete and exit `completePurchase` BEFORE G2 resumes from `currentEntitlements()`.
        await purchaseGate.release()
        let purchaseResult = try await purchaseTask.value
        guard case .purchased(let purchased) = purchaseResult else {
            Issue.record("Expected .purchased, got \(purchaseResult)")
            return
        }
        #expect(purchased.hasPermanentLicense == true)

        let purchasedBroadcast = try #require(await iterator.next())
        #expect(purchasedBroadcast.hasPermanentLicense == true)

        // Now let G2 resume with `currentEntitlements() == []`.
        await readGate.release()
        let readSnapshot = try await readTask.value
        #expect(readSnapshot.hasPermanentLicense == true)
        #expect(readSnapshot.isGateSatisfied == true)
        #endif
    }

    @Test("Grandfathered user with expired subscription succeeds offline without checking billing grace period")
    func grandfatherWithExpiredSubscriptionSucceedsOffline() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: now.addingTimeInterval(-365 * 86_400),
                originalAppVersion: "42",
                environment: .production,
                originalPlatform: .iOS
            )
        )
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                grandfather: Grandfather(iOSBuildBefore: "100")
            ),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.hasPermanentLicense == true)
        #expect(snapshot.isGateSatisfied == true)
        #expect(await backend.gracePeriodCheckCount == 0)
    }

    @Test("offline subscriber waiting with no initial broadcast receives live snapshot once read succeeds")
    func offlineSubscriberReceivesLiveSnapshotOnceOnlineReadCompletes() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ]
        )
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.life"]
            ),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        try await waitForCondition { await service.activeContinuationCount > 0 }

        await backend.setGracePeriodError(nil)
        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 99,
                productID: "com.example.life",
                purchaseDate: now
            )
        ])

        let live = try await service.customerInfo()
        #expect(live.hasPermanentLicense == true)

        let streamed = try #require(await iterator.next())
        #expect(streamed.hasPermanentLicense == true)
    }

    @Test("superseded trial expiry task cannot cancel newly scheduled expiry timer")
    func supersededTrialExpiryTaskDoesNotClearNewTrialExpiryTask() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)

        let gate1 = SleepGate()
        let gate2 = SleepGate()
        let sleepCount = Mutex(0)

        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let index = sleepCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    try await gate1.wait()
                } else {
                    try await gate2.wait()
                }
            }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first.trial.isActive == true)
        try await gate1.waitUntilSleeping()

        // Reset and begin a later trial deadline so task 2 supersedes task 1.
        service.clearCache()
        let laterStart = start.addingTimeInterval(100)
        _ = kvStore.setValue(laterStart, for: .storeKitTrialStartDate)
        clock.withLock { $0 = laterStart }
        _ = try await service.customerInfo()
        let secondActive = try #require(await iterator.next())
        #expect(secondActive.trial.isActive == true)
        try await gate2.waitUntilSleeping()
        #expect(sleepCount.withLock { $0 } == 2)

        // Superseded expiry callbacks with a stale taskID must neither clear the live
        // trialExpiryTaskID nor poison the persisted high-water trial clock.
        let expectedExpiry = laterStart.addingTimeInterval(86_400)
        await service.refreshAfterTrialExpiry(
            taskID: UUID(),
            observedWallClock: expectedExpiry.addingTimeInterval(1)
        )
        #expect(sleepCount.withLock { $0 } == 2)
        #expect(kvStore.value(.storeKitTrialLastSeenDate) != expectedExpiry.addingTimeInterval(1))

        // Advance past trial 2 expiry and release task 2's gate.
        clock.withLock { $0 = expectedExpiry.addingTimeInterval(1) }
        await gate2.release()

        let expired = try #require(await iterator.next())
        #expect(expired.trial == .expired(endedAt: expectedExpiry))
        #expect(expired.isGateSatisfied == false)
    }

    @Test("per-platform Grandfather fails closed when AppTransaction.originalPlatform is unknown")
    func platformGrandfatherFailsClosedOnUnknownPlatform() async throws {
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .unknown
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
            ),
            backend: backend
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.hasPermanentLicense == false)
    }

    @Test("inFlightPurchasedTransactions evicts refunds after TTL, expired subs, and renewals")
    func inFlightPurchaseEvictionAndRevocationSafety() async throws {
        #if !os(visionOS)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start)

        // 1. Absent refunded lifetime purchase expires after 30s TTL instead of resurrecting forever.
        let refundBackend = FakeStoreKitBackend(entitlements: [])
        let lifetimeTx = StoreKitTransactionRecord(
            id: 901,
            productID: "com.example.life",
            purchaseDate: start
        )
        await refundBackend.setNextPurchaseOutcome(.success(lifetimeTx))
        let refundService = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: refundBackend,
            now: { clock.withLock { $0 } }
        )
        _ = try await refundService.purchase("com.example.life")
        // Within TTL, lagging currentEntitlements() still preserves purchase.
        clock.withLock { $0 = start.addingTimeInterval(15) }
        #expect(try await refundService.customerInfo().hasPermanentLicense == true)
        // Past 30s TTL with no active entitlement returned by StoreKit, access clears.
        clock.withLock { $0 = start.addingTimeInterval(31) }
        #expect(try await refundService.customerInfo().hasPermanentLicense == false)

        // 2. Expired in-flight subscription does not poison expiredSubscriptionGroupIDs offline.
        clock.withLock { $0 = start }
        let subBackend = FakeStoreKitBackend(entitlements: [])
        await subBackend.setGracePeriodError(URLError(.notConnectedToInternet))
        let shortSub = StoreKitTransactionRecord(
            id: 902,
            productID: "com.example.monthly",
            subscriptionGroupID: "g1",
            purchaseDate: start,
            expirationDate: start.addingTimeInterval(10)
        )
        await subBackend.setNextPurchaseOutcome(.success(shortSub))
        let subService = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: subBackend,
            now: { clock.withLock { $0 } }
        )
        _ = try await subService.purchase("com.example.monthly")
        clock.withLock { $0 = start.addingTimeInterval(11) }
        let postExpiry = try await subService.customerInfo()
        #expect(postExpiry.isPro == false)
        #expect(await subBackend.gracePeriodCheckCount == 0)

        // 3. Newer active renewal supersedes in-flight tx even within TTL, preventing later resurrection.
        clock.withLock { $0 = start }
        let renewBackend = FakeStoreKitBackend(entitlements: [])
        let originalSub = StoreKitTransactionRecord(
            id: 903,
            productID: "com.example.monthly",
            subscriptionGroupID: "g1",
            purchaseDate: start,
            expirationDate: start.addingTimeInterval(3600)
        )
        await renewBackend.setNextPurchaseOutcome(.success(originalSub))
        let renewService = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly", "com.example.annual"]),
            backend: renewBackend,
            now: { clock.withLock { $0 } }
        )
        _ = try await renewService.purchase("com.example.monthly")
        let renewalSub = StoreKitTransactionRecord(
            id: 904,
            productID: "com.example.annual",
            subscriptionGroupID: "g1",
            purchaseDate: start.addingTimeInterval(5),
            expirationDate: start.addingTimeInterval(86_400)
        )
        await renewBackend.setEntitlements([renewalSub])
        #expect(try await renewService.customerInfo().isPro == true)
        // Renewal is later refunded (within 30s of original purchase); original tx 903 must NOT resurrect.
        await renewBackend.setEntitlements([])
        clock.withLock { $0 = start.addingTimeInterval(10) }
        #expect(try await renewService.customerInfo().isPro == false)

        // 4. Revocation delivered while `await transaction.finish()` is suspended is not wiped out.
        clock.withLock { $0 = start }
        let finishGate = SleepGate()
        let revokedTx = StoreKitTransactionRecord(
            id: 905,
            productID: "com.example.life",
            purchaseDate: start,
            finish: {
                try? await finishGate.wait()
            }
        )
        let concurrentRevokeBackend = FakeStoreKitBackend(entitlements: [])
        await concurrentRevokeBackend.setNextPurchaseOutcome(.success(revokedTx))
        let concurrentService = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: concurrentRevokeBackend,
            now: { clock.withLock { $0 } }
        )
        var iterator = concurrentService.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iterator.next())
        let purchaseTask = Task { try await concurrentService.purchase("com.example.life") }
        let updateFinished = SleepGate()
        defer {
            purchaseTask.cancel()
            Task {
                await finishGate.release()
                await updateFinished.release()
            }
        }
        try await finishGate.waitUntilSleeping()
        await concurrentRevokeBackend.emitTransactionUpdate(
            StoreKitTransactionRecord(
                id: 905,
                productID: "com.example.life",
                purchaseDate: start,
                revocationDate: start.addingTimeInterval(1),
                finish: {
                    await updateFinished.release()
                }
            )
        )
        // Wait deterministically for handleTransactionUpdate to record invalidation & finish tx.
        try await updateFinished.wait(timeout: .seconds(10))
        await finishGate.release()
        let result = try await purchaseTask.value
        guard case .purchased(let snapshot) = result else {
            Issue.record("Expected .purchased result")
            return
        }
        #expect(snapshot.hasPermanentLicense == false)
        #expect(try await concurrentService.customerInfo().hasPermanentLicense == false)
        #endif
    }

    @Test("resolvedAppTransaction does not cache pre-clear receipt across clearCache() or sync()")
    func resolvedAppTransactionGuardsAgainstClearAndSyncReentrancy() async throws {
        let appTxGate = SleepGate()
        let callCount = Mutex(0)
        let accountAReceipt = StoreKitAppTransactionInfo(
            originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppVersion: "1.0",
            environment: .production,
            originalPlatform: .iOS
        )
        let accountBReceipt = StoreKitAppTransactionInfo(
            originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppVersion: "5.0",
            environment: .production,
            originalPlatform: .iOS
        )
        let receiptBox = Mutex(accountAReceipt)
        let backend = FakeStoreKitBackend(
            onAppTransaction: {
                let n = callCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    try? await appTxGate.wait()
                }
            },
            appTransactionProvider: {
                receiptBox.withLock { $0 }
            }
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: backend
        )

        let taskA = Task { try await service.customerInfo() }
        defer {
            taskA.cancel()
            Task { await appTxGate.release() }
        }
        try await appTxGate.waitUntilSleeping()

        // Account A signs out and Account B updates the receipt.
        receiptBox.withLock { $0 = accountBReceipt }
        _ = service.clearCache()
        let taskB = Task { try await service.customerInfo() }
        defer { taskB.cancel() }
        // Let taskA finish first so it attempts to write Account A's receipt into cachedAppTransaction.
        await appTxGate.release()
        _ = try await taskA.value
        let accountBSnapshot = try await taskB.value
        #expect(accountBSnapshot.hasPermanentLicense == false)

        // Subsequent reads for Account B also stay false (cachedAppTransaction was not poisoned).
        let nextB = try await service.customerInfo()
        #expect(nextB.hasPermanentLicense == false)
    }

    @Test("customerInfo retries when clearCache fires mid-evaluation instead of returning Account A snapshot")
    func customerInfoRetriesAcrossClearCache() async throws {
        let entitlementsGate = SleepGate()
        let callCount = Mutex(0)
        let accountAReceipt = StoreKitAppTransactionInfo(
            originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppVersion: "1.0",
            environment: .production,
            originalPlatform: .iOS
        )
        let accountBReceipt = StoreKitAppTransactionInfo(
            originalPurchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppVersion: "5.0",
            environment: .production,
            originalPlatform: .iOS
        )
        let backend = FakeStoreKitBackend(
            appTransaction: accountAReceipt,
            onCurrentEntitlements: {
                let n = callCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    try? await entitlementsGate.wait()
                }
            }
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: backend
        )

        let infoTask = Task { try await service.customerInfo() }
        defer {
            infoTask.cancel()
            Task { await entitlementsGate.release() }
        }
        try await entitlementsGate.waitUntilSleeping()
        await backend.setAppTransaction(accountBReceipt)
        _ = service.clearCache()
        await entitlementsGate.release()

        let snapshot = try await infoTask.value
        #expect(snapshot.hasPermanentLicense == false)
    }

    @Test("register retries when pre-clear initial evaluation fails and clearCache fires mid-flight")
    func registerRetriesAfterPreClearFailure() async throws {
        let graceGate = SleepGate()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiredSub = StoreKitTransactionRecord(
            id: 1,
            productID: "com.example.monthly",
            subscriptionGroupID: "g1",
            purchaseDate: start.addingTimeInterval(-31 * 86_400),
            expirationDate: start.addingTimeInterval(-60)
        )
        let backend = FakeStoreKitBackend(
            entitlements: [expiredSub],
            onGracePeriodCheck: {
                try? await graceGate.wait()
            }
        )
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: backend,
            now: { start }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        try await graceGate.waitUntilSleeping()

        // Switch to a grandfathered Account B and clear cache before Account A's offline failure returns.
        await backend.setAppTransaction(
            StoreKitAppTransactionInfo(
                originalPurchaseDate: start,
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .iOS
            )
        )
        _ = service.clearCache()
        await graceGate.release()

        let initial = try #require(await iterator.next())
        #expect(initial.hasPermanentLicense == true)
    }

    @Test("revoked AppTransaction blocks Grandfather and extractAppRevocationDate parses unix-ms JSON")
    func revokedAppTransactionBlocksGrandfatherAndParsesJson() async throws {
        let installDate = Date(timeIntervalSince1970: 1_700_000_000)
        let revokedAt = installDate.addingTimeInterval(3_600)
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: installDate,
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .iOS,
                revocationDate: revokedAt
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: backend,
            now: { revokedAt.addingTimeInterval(60) }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.hasPermanentLicense == false)
        #expect(snapshot.isPaid == false)

        let validJSON = Data(#"{"appRevocationDate":1700003600000}"#.utf8)
        #expect(
            LiveStoreKitBackend.extractAppRevocationDate(from: validJSON)
                == Date(timeIntervalSince1970: 1_700_003_600)
        )
        #expect(LiveStoreKitBackend.extractAppRevocationDate(from: Data(#"{}"#.utf8)) == nil)
        #expect(LiveStoreKitBackend.extractAppRevocationDate(from: Data("not-json".utf8)) == nil)
    }

    @Test("undecodable trial anchors fail closed and lastSeenDate writes throttle")
    func undecodableAndUnwritableAnchorsFailClosedAndLastSeenThrottles() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        // Undecodable trial start date fails closed to .none.
        let badStartStore = FaultyTrialStore()
        badStartStore.undecodableKeys.insert(KVKey<Date>.storeKitTrialStartDate.name)
        let badStartService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(badStartStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { start }
        )
        #expect(try await badStartService.customerInfo().trial == .none)

        // Undecodable lastSeenDate fails closed to .none.
        let badLastSeenStore = FaultyTrialStore()
        badLastSeenStore.undecodableKeys.insert(KVKey<Date>.storeKitTrialLastSeenDate.name)
        let badLastSeenService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(badLastSeenStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { start }
        )
        #expect(try await badLastSeenService.customerInfo().trial == .none)

        // Unwritable missing lastSeenDate fails closed to .none.
        let readOnlyLastSeenStore = FaultyTrialStore()
        readOnlyLastSeenStore.failWriteKeys.insert(KVKey<Date>.storeKitTrialLastSeenDate.name)
        let readOnlyLastSeenService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(readOnlyLastSeenStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { start }
        )
        #expect(try await readOnlyLastSeenService.customerInfo().trial == .none)

        // Found lastSeenDate writes throttle within half skew tolerance (30s for 60s skew).
        let clock = Mutex(start)
        let throttledStore = FaultyTrialStore()
        let throttledService = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(14, anchor: .keyValueStore(throttledStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } }
        )
        _ = try await throttledService.customerInfo()
        let lastSeenKey = KVKey<Date>.storeKitTrialLastSeenDate.name
        #expect(throttledStore.writeCount(for: lastSeenKey) == 1)

        clock.withLock { $0 = start.addingTimeInterval(20) }
        _ = try await throttledService.customerInfo()
        #expect(throttledStore.writeCount(for: lastSeenKey) == 1)

        clock.withLock { $0 = start.addingTimeInterval(40) }
        _ = try await throttledService.customerInfo()
        #expect(throttledStore.writeCount(for: lastSeenKey) == 2)
    }

    @Test("postFetchTime honors clock advance and concurrent purchases during currentEntitlements")
    func postFetchTimeAndGroupSupersession() async throws {
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(baseTime)
        let expiredSub = StoreKitTransactionRecord(
            id: 10,
            productID: "com.example.monthly",
            subscriptionGroupID: "grp",
            purchaseDate: baseTime.addingTimeInterval(-86_400),
            expirationDate: baseTime.addingTimeInterval(2)
        )
        let fetchGate = SleepGate()
        let backend = FakeStoreKitBackend(
            entitlements: [expiredSub],
            onCurrentEntitlements: {
                try? await fetchGate.wait()
            }
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { clock.withLock { $0 } }
        )

        let task = Task { try await service.customerInfo() }
        defer {
            task.cancel()
            Task { await fetchGate.release() }
        }
        try await fetchGate.waitUntilSleeping()
        // Advance clock past expiredSub's expiration while backend.currentEntitlements() awaits;
        // postFetchTime sees the advanced clock and expires the stale subscription immediately.
        clock.withLock { $0 = baseTime.addingTimeInterval(5) }
        await fetchGate.release()

        let snapshot = try await task.value
        #expect(snapshot.isPro == false)
        #expect(snapshot.trial == .none)

        // Concurrent purchase recorded after clock jumped forward +120s during currentEntitlements()
        // is retained by postFetchTime (and negative clock skew >= -60s stays valid).
        #if !os(visionOS)
        let clock2 = Mutex(baseTime)
        let gate2 = SleepGate()
        let calls2 = Mutex(0)
        let backend2 = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let count = calls2.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    try? await gate2.wait()
                }
            }
        )
        let service2 = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend2,
            now: { clock2.withLock { $0 } }
        )
        let readTask = Task { try await service2.customerInfo() }
        defer {
            readTask.cancel()
            Task { await gate2.release() }
        }
        try await gate2.waitUntilSleeping()

        clock2.withLock { $0 = baseTime.addingTimeInterval(120) }
        await backend2.setNextPurchaseOutcome(
            .success(
                StoreKitTransactionRecord(
                    id: 55,
                    productID: "com.example.life",
                    purchaseDate: baseTime.addingTimeInterval(120)
                )
            )
        )
        _ = try await service2.purchase("com.example.life")
        await gate2.release()

        let readSnapshot = try await readTask.value
        #expect(readSnapshot.hasPermanentLicense == true)

        // Small backward clock jitter (-30s) still keeps the valid in-flight purchase alive.
        clock2.withLock { $0 = baseTime.addingTimeInterval(90) }
        let skewedSnapshot = try await service2.customerInfo()
        #expect(skewedSnapshot.hasPermanentLicense == true)
        #endif
    }

    @Test("unconfigured verified transaction in same subscriptionGroupID supersedes in-flight purchase")
    func unconfiguredGroupTransactionSupersedesInFlight() async throws {
        #if !os(visionOS)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let monthlyInFlight = StoreKitTransactionRecord(
            id: 1,
            productID: "com.example.monthly",
            subscriptionGroupID: "grp",
            purchaseDate: now,
            expirationDate: now.addingTimeInterval(86_400)
        )
        let unconfiguredAnnual = StoreKitTransactionRecord(
            id: 2,
            productID: "com.example.hidden.tier",
            subscriptionGroupID: "grp",
            purchaseDate: now.addingTimeInterval(10),
            expirationDate: now.addingTimeInterval(365 * 86_400)
        )
        let backend = FakeStoreKitBackend(entitlements: [])
        await backend.setNextPurchaseOutcome(.success(monthlyInFlight))

        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )
        _ = try await service.purchase("com.example.monthly")

        // Server now returns a newer verified transaction in the same group whose productID
        // isn't in configuration.allProductIDs; the stale in-flight monthly must be superseded.
        await backend.setEntitlements([unconfiguredAnnual])
        let refreshed = try await service.customerInfo()
        #expect(refreshed.isPro == false)
        #endif
    }

    @Test("completePurchase returns verified purchase snapshot when concurrent restore advances generation")
    func completePurchaseRaceReturnsVerifiedSnapshot() async throws {
        #if !os(visionOS)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let purchaseRecord = StoreKitTransactionRecord(
            id: 77,
            productID: "com.example.monthly",
            subscriptionGroupID: "grp",
            purchaseDate: now,
            expirationDate: now.addingTimeInterval(86_400)
        )
        let callCounter = Mutex(0)
        let purchaseGate = SleepGate()
        let backend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let count = callCounter.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    try? await purchaseGate.wait()
                }
            }
        )
        await backend.setNextPurchaseOutcome(.success(purchaseRecord))

        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )

        let purchaseTask = Task { try await service.purchase("com.example.monthly") }
        defer {
            purchaseTask.cancel()
            Task { await purchaseGate.release() }
        }
        try await purchaseGate.waitUntilSleeping()

        // Concurrent restorePurchases evicts pre-sync in-flight purchases and commits a newer free generation.
        let concurrent = try await service.restorePurchases()
        #expect(concurrent.isPro == false)

        await purchaseGate.release()
        let result = try await purchaseTask.value
        guard case .purchased(let purchasedSnapshot) = result else {
            Issue.record("Expected .purchased result")
            return
        }
        #expect(purchasedSnapshot.isPro == true)
        #endif
    }

    @Test("Transaction.updates listener stays active across subscriber disconnects without explicit startListening")
    func listenerSurvivesDisconnectWithoutStartListening() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(entitlements: [])
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        // First subscriber attaches (starts listener lazily), receives initial free snapshot, and disconnects.
        let subscriber1 = Task {
            var iterator = service.customerInfoStream().makeAsyncIterator()
            return await iterator.next()
        }
        let first = await subscriber1.value
        #expect(first?.hasPermanentLicense == false)
        try await waitForCondition { await service.activeContinuationCount == 0 }

        // Background purchase lands while zero stream subscribers are attached.
        let finishTracker = FinishTracker()
        let finishGate = SleepGate()
        let life = StoreKitTransactionRecord(
            id: 900,
            productID: "com.example.life",
            purchaseDate: now,
            finish: {
                finishTracker.record(900)
                await finishGate.release()
            }
        )
        await backend.setEntitlements([life])
        await backend.emitTransactionUpdate(life)
        try await finishGate.wait(timeout: .seconds(10))
        #expect(finishTracker.finishedIDs == [900])

        // New subscriber immediately sees the updated entitlement cached by the persistent listener.
        var iterator2 = service.customerInfoStream().makeAsyncIterator()
        let second = try #require(await iterator2.next())
        #expect(second.hasPermanentLicense == true)
    }

    @Test("non-renewing or expirationless subscription and wrong-type lifetime entitlements are rejected")
    func wrongProductTypeOrMissingExpirationIsRejected() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    productType: .nonRenewable,
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(3600)
                ),
                StoreKitTransactionRecord(
                    id: 2,
                    productID: "com.example.monthly",
                    productType: .autoRenewable,
                    purchaseDate: now,
                    expirationDate: nil
                ),
                StoreKitTransactionRecord(
                    id: 3,
                    productID: "com.example.life",
                    productType: .consumable,
                    purchaseDate: now
                ),
                StoreKitTransactionRecord(
                    id: 4,
                    productID: "com.example.life",
                    productType: .autoRenewable,
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(3600)
                ),
            ]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.life"]
            ),
            backend: backend,
            now: { now }
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == false)
        #expect(snapshot.hasPermanentLicense == false)
        #expect(snapshot.isGateSatisfied == false)
    }

    @Test("mid-session AppTransaction revocation drops grandfathered license without clearCache")
    func midSessionAppTransactionRevocationDropsGrandfatherImmediately() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            appTransaction: StoreKitAppTransactionInfo(
                originalPurchaseDate: now.addingTimeInterval(-86_400),
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .iOS
            )
        )
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                grandfather: Grandfather(iOSBuildBefore: "2.0")
            ),
            backend: backend,
            now: { now }
        )

        #expect(try await service.customerInfo().hasPermanentLicense == true)

        await backend.setAppTransaction(
            StoreKitAppTransactionInfo(
                originalPurchaseDate: now.addingTimeInterval(-86_400),
                originalAppVersion: "1.0",
                environment: .production,
                originalPlatform: .iOS,
                revocationDate: now
            )
        )
        #expect(try await service.customerInfo().hasPermanentLicense == false)
    }

    @Test("completePurchase retries across mid-evaluation clearCache and ignores superseded justPurchased")
    func completePurchaseRetriesOnClearCacheAndChecksLiveSupersession() async throws {
        #if !os(visionOS)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Mid-evaluation clearCache() triggers retry instead of returning EntitlementSnapshot().
        let evalGate = SleepGate()
        let evalCalls = Mutex(0)
        let tx = StoreKitTransactionRecord(
            id: 401,
            productID: "com.example.life",
            purchaseDate: now
        )
        let retryBackend = FakeStoreKitBackend(
            entitlements: [],
            onCurrentEntitlements: {
                let n = evalCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    try? await evalGate.wait()
                }
            }
        )
        await retryBackend.setNextPurchaseOutcome(.success(tx))
        let retryService = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: retryBackend,
            now: { now }
        )
        let purchaseTask = Task { try await retryService.purchase("com.example.life") }
        defer {
            purchaseTask.cancel()
            Task { await evalGate.release() }
        }
        try await evalGate.waitUntilSleeping()
        // New account already owns lifetime after clearCache.
        await retryBackend.setEntitlements([
            StoreKitTransactionRecord(id: 402, productID: "com.example.life", purchaseDate: now)
        ])
        _ = retryService.clearCache()
        await evalGate.release()
        let retryResult = try await purchaseTask.value
        guard case .purchased(let retrySnapshot) = retryResult else {
            Issue.record("Expected .purchased")
            return
        }
        #expect(retrySnapshot.hasPermanentLicense == true)
        #expect(evalCalls.withLock { $0 } >= 2)

        // 2. justPurchased is suppressed when liveRecords already holds a superseding unconfigured tier.
        let olderPurchased = StoreKitTransactionRecord(
            id: 410,
            productID: "com.example.monthly",
            subscriptionGroupID: "grp",
            purchaseDate: now,
            expirationDate: now.addingTimeInterval(3600)
        )
        let newerUnconfigured = StoreKitTransactionRecord(
            id: 411,
            productID: "com.example.other.tier",
            subscriptionGroupID: "grp",
            purchaseDate: now.addingTimeInterval(5),
            expirationDate: now.addingTimeInterval(86_400)
        )
        let supersedeBackend = FakeStoreKitBackend(entitlements: [newerUnconfigured])
        await supersedeBackend.setNextPurchaseOutcome(.success(olderPurchased))
        let supersedeService = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: supersedeBackend,
            now: { now }
        )
        let supersedeResult = try await supersedeService.purchase("com.example.monthly")
        guard case .purchased(let supersedeSnapshot) = supersedeResult else {
            Issue.record("Expected .purchased")
            return
        }
        #expect(supersedeSnapshot.isPro == false)
        #endif
    }

    @Test("trial expiry sleep loop breaks on >60s wall-clock rollback and retries transient refresh errors")
    func trialExpiryHandlesClockRollbackAndRetriesTransientErrors() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. >60s backward rollback breaks expiry sleep loop and immediately broadcasts expired.
        let clock1 = Mutex(start)
        let kvStore1 = InMemoryKeyValueStore()
        _ = kvStore1.setValue(start, for: .storeKitTrialStartDate)
        let gate1 = SleepGate()
        let service1 = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore1))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock1.withLock { $0 } },
            sleep: { _ in try await gate1.wait() }
        )
        var iter1 = service1.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter1.next())
        try await gate1.waitUntilSleeping()

        // Roll wall clock backward > 60s.
        clock1.withLock { $0 = start.addingTimeInterval(-3_600) }
        await gate1.release()
        let rolledBack = try #require(await iter1.next())
        #expect(rolledBack.trial == .expired(endedAt: start.addingTimeInterval(86_400)))

        // 2. Transient error during refreshAfterTrialExpiry retries via bounded backoff until recovered.
        let subExpiry = start.addingTimeInterval(600)
        let clock2 = Mutex(start)
        let trialSub = StoreKitTransactionRecord(
            id: 700,
            productID: "com.example.monthly",
            subscriptionGroupID: "g-retry",
            purchaseDate: start,
            expirationDate: subExpiry,
            isIntroductoryFreeTrial: true
        )
        let retryBackend = FakeStoreKitBackend(entitlements: [trialSub])
        let sleepRecorder = Mutex<[Duration]>([])
        let initialSleepGate = SleepGate()
        let retrySleepGate = SleepGate()
        let sleepCounter = Mutex(0)
        let service2 = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: retryBackend,
            now: { clock2.withLock { $0 } },
            sleep: { duration in
                sleepRecorder.withLock { $0.append(duration) }
                let index = sleepCounter.withLock { c -> Int in
                    c += 1
                    return c
                }
                if index == 1 {
                    try await initialSleepGate.wait()
                } else {
                    try await retrySleepGate.wait()
                }
            }
        )

        var iter2 = service2.customerInfoStream().makeAsyncIterator()
        let active2 = try #require(await iter2.next())
        #expect(active2.trial.isActive == true)
        try await initialSleepGate.waitUntilSleeping()

        // Move past expiry with expired sub triggering transient offline grace error first.
        clock2.withLock { $0 = subExpiry.addingTimeInterval(1) }
        await retryBackend.setGracePeriodError(URLError(.notConnectedToInternet))
        await initialSleepGate.release()
        try await retrySleepGate.waitUntilSleeping()

        #expect(sleepRecorder.withLock { $0.count } == 2)
        #expect(sleepRecorder.withLock { $0[1] } == .seconds(5))

        // Recover network and release retry timer -> expired snapshot broadcasts.
        await retryBackend.setGracePeriodError(nil)
        await retrySleepGate.release()
        let expired2 = try #require(await iter2.next())
        #expect(expired2.isPro == false)
        #expect(expired2.trial == .none)
    }

    @Test("trial expiry propagates mid-trial observed wall clock to highestObservedClock on rollback")
    func trialExpiryMidTrialRollbackPropagatesObservedClock() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(start)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let chunk1Gate = SleepGate()
        let chunk2Gate = SleepGate()
        let chunkIndex = Mutex(0)
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(7, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let index = chunkIndex.withLock { c -> Int in
                    c += 1
                    return c
                }
                if index == 1 {
                    try await chunk1Gate.wait()
                } else {
                    try await chunk2Gate.wait()
                }
            }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iter.next())
        #expect(initial.trial.isActive == true)
        try await chunk1Gate.waitUntilSleeping()

        // Advance forward to Day 3 before the 24h chunk wakes up, then sleep again.
        clock.withLock { $0 = start.addingTimeInterval(3 * 86_400) }
        await chunk1Gate.release()
        try await chunk2Gate.waitUntilSleeping()

        // Roll backward to Day 1 (still after startedAt) while chunk 2 sleeps.
        clock.withLock { $0 = start.addingTimeInterval(86_400) }
        await chunk2Gate.release()

        let rolledBack = try #require(await iter.next())
        #expect(rolledBack.trial == .expired(endedAt: start.addingTimeInterval(7 * 86_400)))
        #expect(rolledBack.isPro == false)
    }

    #if canImport(UIKit) && !os(watchOS)
    @Test("purchase(_:confirmIn:) overloads type-check for product ID and StoreKitProduct")
    func purchaseConfirmInOverloadsTypeCheck() {
        let byID: (StoreKitPaywallService) -> (String, UIScene) async throws -> StoreKitPurchaseResult =
            { service in { try await service.purchase($0, confirmIn: $1) } }
        let byProduct: (StoreKitPaywallService) -> (StoreKitProduct, UIScene) async throws -> StoreKitPurchaseResult =
            { service in { try await service.purchase($0, confirmIn: $1) } }
        _ = (byID, byProduct)
    }
    #endif

    @Test("trial expiry advances lastWallClock monotonically across sleep and persists rollback high-water")
    func trialExpirySleepAdvancesLastWallClockAndPersistsRollbackHighWater() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(86_400)
        // Start in the final hour of a 1-day trial so sleep is 3600s.
        let clock = Mutex(start.addingTimeInterval(23 * 3_600))
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let gate = SleepGate()
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in try await gate.wait() },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iter.next())
        #expect(initial.trial.isActive == true)
        try await gate.waitUntilSleeping()

        // After 3600s real monotonic time, rewind wall clock 59m back to start + 23h + 60s.
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(3_600)) }
        clock.withLock { $0 = start.addingTimeInterval(23 * 3_600 + 60) }
        await gate.release()

        let expired = try #require(await iter.next())
        #expect(expired.trial == .expired(endedAt: expiresAt))
        #expect(expired.isPro == false)
        // Both persisted high-water and clearCache/relaunch preserve expiration at the rewound clock.
        #expect(kvStore.value(.storeKitTrialLastSeenDate) == expiresAt)
        #expect(service.clearCache() == true)
        let afterClear = try await service.customerInfo()
        #expect(afterClear.trial == .expired(endedAt: expiresAt))
        #expect(afterClear.isGateSatisfied == false)

        let relaunched = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } }
        )
        let afterRelaunch = try await relaunched.customerInfo()
        #expect(afterRelaunch.trial == .expired(endedAt: expiresAt))
        #expect(afterRelaunch.isGateSatisfied == false)
    }

    @Test("trial expiry persists chunk wakeup clock and resists clearCache and relaunch rollback")
    func trialHighWaterPersistedAcrossWakeupsAndClearCache() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(7 * 86_400)
        let clock = Mutex(start)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let chunk1Gate = SleepGate()
        let chunk2Gate = SleepGate()
        let chunkIndex = Mutex(0)
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(7, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let index = chunkIndex.withLock { c -> Int in
                    c += 1
                    return c
                }
                if index == 1 {
                    try await chunk1Gate.wait()
                } else {
                    try await chunk2Gate.wait()
                }
            }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter.next())
        try await chunk1Gate.waitUntilSleeping()

        // Wake after advancing to Day 3; chunk 2 wakeup records Day 3 to persistent storage.
        let day3 = start.addingTimeInterval(3 * 86_400)
        clock.withLock { $0 = day3 }
        await chunk1Gate.release()
        try await chunk2Gate.waitUntilSleeping()
        #expect(kvStore.value(.storeKitTrialLastSeenDate) == day3)

        // Roll back to Day 1, release chunk 2, then test clearCache() and relaunch at Day 1.
        let day1 = start.addingTimeInterval(86_400)
        clock.withLock { $0 = day1 }
        await chunk2Gate.release()

        let rolledBack = try #require(await iter.next())
        #expect(rolledBack.trial == .expired(endedAt: expiresAt))

        #expect(service.clearCache() == true)
        let afterClear = try await service.customerInfo()
        #expect(afterClear.trial == .expired(endedAt: expiresAt))

        let relaunched = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(7, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } }
        )
        let afterRelaunch = try await relaunched.customerInfo()
        #expect(afterRelaunch.trial == .expired(endedAt: expiresAt))
    }

    @Test("offline-attached subscriber receives matching live snapshot equal to prior lastBroadcast")
    func offlineSubscriberReceivesMatchingLiveSnapshotAfterDisconnect() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            gracePeriodProductIDs: ["com.example.monthly"]
        )
        let service = StoreKitPaywallService(
            configuration: .subscriptions(productIDs: ["com.example.monthly"]),
            backend: backend,
            now: { now }
        )

        // 1. Online subscriber populates lastBroadcast with billing-grace Pro snapshot, then disconnects.
        let subscriber1 = Task {
            var iter1 = service.customerInfoStream().makeAsyncIterator()
            return await iter1.next()
        }
        let first = try #require(await subscriber1.value)
        #expect(first.isInBillingGracePeriod == true)
        #expect(first.isPro == true)
        try await waitForCondition { await service.activeContinuationCount == 0 }

        // 2. While offline, a new subscriber attaches without receiving an initial value.
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        var iter2 = service.customerInfoStream().makeAsyncIterator()
        try await waitForCondition { await service.activeContinuationCount > 0 }

        // 3. Recovery produces the exact same snapshot (== lastBroadcast); iter2 must still receive it.
        await backend.setGracePeriodError(nil)
        let live = try await service.customerInfo()
        #expect(live.isInBillingGracePeriod == true)
        #expect(live.isPro == true)

        let streamed = try #require(await iter2.next())
        #expect(streamed == live)
    }

    @Test("stream subscriber whose initial check fails still receives newer concurrent committed snapshot")
    func slowFailingInitialRegistrationReceivesConcurrentCommit() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let gate = SleepGate()
        let backend = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: now.addingTimeInterval(-31 * 86_400),
                    expirationDate: now.addingTimeInterval(-60)
                )
            ],
            onGracePeriodCheck: {
                try? await gate.wait()
            }
        )
        await backend.setGracePeriodError(URLError(.notConnectedToInternet))
        let service = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.life"]
            ),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        try await gate.waitUntilSleeping()

        // While register() is stalled on failing billing-grace check, lifetime entitlement commits.
        await backend.setEntitlements([
            StoreKitTransactionRecord(
                id: 99,
                productID: "com.example.life",
                purchaseDate: now
            )
        ])
        let committed = try await service.customerInfo()
        #expect(committed.hasPermanentLicense == true)

        // Release register()'s initial check so it fails; subscriber must immediately receive `committed`.
        await gate.release()
        let streamed = try #require(await iterator.next())
        #expect(streamed.hasPermanentLicense == true)
    }

    @Test("trial rollback before startedAt and offline refreshAfterTrialExpiry still persist high-water clock")
    func trialRollbackBeforeStartAndOfflineExpiryPersistHighWater() async throws {
        // 1. Rewind earlier than startedAt - tolerance after full monotonic sleep still persists expiresAt.
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(86_400)
        let clock = Mutex(start.addingTimeInterval(23 * 3_600))
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let gate = SleepGate()
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in try await gate.wait() },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter.next())
        try await gate.waitUntilSleeping()

        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(3_600)) }
        clock.withLock { $0 = start.addingTimeInterval(-3_600) }
        await gate.release()

        let expired = try #require(await iter.next())
        #expect(expired.trial == .expired(endedAt: expiresAt))
        #expect(kvStore.value(.storeKitTrialLastSeenDate) == expiresAt)

        // Relaunch moving clock back into trial window remains expired due to persisted high-water.
        clock.withLock { $0 = start.addingTimeInterval(23 * 3_600 + 60) }
        let relaunched = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } }
        )
        #expect((try await relaunched.customerInfo()).trial == .expired(endedAt: expiresAt))

        // 2. Hybrid subscription grace check failure during refreshAfterTrialExpiry still persists observedWallClock.
        let start2 = Date(timeIntervalSince1970: 1_700_500_000)
        let expiresAt2 = start2.addingTimeInterval(86_400)
        let clock2 = Mutex(start2.addingTimeInterval(23 * 3_600))
        let monoBase2 = ContinuousClock.now
        let mono2 = Mutex(monoBase2)
        let kv2 = InMemoryKeyValueStore()
        _ = kv2.setValue(start2, for: .storeKitTrialStartDate)
        let gate2 = SleepGate()
        let retrySleepReached = SleepGate()
        let sleepCallCount = Mutex(0)
        let backend2 = FakeStoreKitBackend(
            entitlements: [
                StoreKitTransactionRecord(
                    id: 1,
                    productID: "com.example.monthly",
                    subscriptionGroupID: "g1",
                    purchaseDate: start2.addingTimeInterval(-30 * 86_400),
                    expirationDate: start2
                )
            ]
        )
        let service2 = StoreKitPaywallService(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                trial: .days(1, anchor: .keyValueStore(kv2))
            ),
            backend: backend2,
            now: { clock2.withLock { $0 } },
            sleep: { _ in
                let call = sleepCallCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                guard call == 1 else {
                    await retrySleepReached.release()
                    throw CancellationError()
                }
                try await gate2.wait()
            },
            monotonicNow: { mono2.withLock { $0 } }
        )
        var iter2 = service2.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter2.next())
        try await gate2.waitUntilSleeping()

        // Make evaluateSnapshot throw during refreshAfterTrialExpiry while advancing monotonic 3600s and rewinding clock.
        await backend2.setGracePeriodError(URLError(.notConnectedToInternet))
        mono2.withLock { $0 = monoBase2.advanced(by: .seconds(3_600)) }
        clock2.withLock { $0 = start2.addingTimeInterval(23 * 3_600 + 60) }
        await gate2.release()
        try await retrySleepReached.wait(timeout: .seconds(10))
        #expect(kv2.value(.storeKitTrialLastSeenDate) == expiresAt2)
        withExtendedLifetime(iter2) {}
    }

    @Test("sub-tolerance clock rollback and throttled writes cannot resurrect an expired trial")
    func subToleranceRollbackAndThrottledWritesDoNotResurrectExpiredTrial() async throws {
        // 1. Live monotonic expiry loop: exhausting full monotonic sleep while stepping wall clock
        // backward within tolerance must emit `.expired` and persist `expiresAt` immediately.
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(86_400)
        let clock = Mutex(expiresAt.addingTimeInterval(-50))
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let gate = SleepGate()
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in try await gate.wait() },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iter.next())
        #expect(initial.trial == .active(startedAt: start, expiresAt: expiresAt))
        try await gate.waitUntilSleeping()

        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(50)) }
        clock.withLock { $0 = expiresAt.addingTimeInterval(-50) }
        await gate.release()

        let expired = try #require(await iter.next())
        #expect(expired.trial == .expired(endedAt: expiresAt))
        #expect(kvStore.value(.storeKitTrialLastSeenDate) == expiresAt)

        // 2. Crossing `expiresAt` within `< writeInterval` persists unthrottled and survives rollback.
        let start2 = Date(timeIntervalSince1970: 1_700_200_000)
        let expiresAt2 = start2.addingTimeInterval(86_400)
        let clock2 = Mutex(expiresAt2.addingTimeInterval(-10))
        let kv2 = InMemoryKeyValueStore()
        _ = kv2.setValue(start2, for: .storeKitTrialStartDate)
        let service2 = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kv2))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock2.withLock { $0 } }
        )

        #expect((try await service2.customerInfo()).trial == .active(startedAt: start2, expiresAt: expiresAt2))
        #expect(kv2.value(.storeKitTrialLastSeenDate) == expiresAt2.addingTimeInterval(-10))

        // Minor pre-expiry NTP jitter stays active while before expiresAt.
        clock2.withLock { $0 = expiresAt2.addingTimeInterval(-25) }
        #expect((try await service2.customerInfo()).trial == .active(startedAt: start2, expiresAt: expiresAt2))

        // Crossing expiresAt by 5s (< 30s writeInterval) persists immediately (`crossedExpiry`).
        clock2.withLock { $0 = expiresAt2.addingTimeInterval(5) }
        #expect((try await service2.customerInfo()).trial == .expired(endedAt: expiresAt2))
        #expect(kv2.value(.storeKitTrialLastSeenDate) == expiresAt2.addingTimeInterval(5))

        // Sub-tolerance rollback after relaunch stays `.expired`.
        clock2.withLock { $0 = expiresAt2.addingTimeInterval(-20) }
        let relaunched = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kv2))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock2.withLock { $0 } }
        )
        #expect((try await relaunched.customerInfo()).trial == .expired(endedAt: expiresAt2))
    }

    @Test("completePurchase raced by clearCache after transaction finish drops pre-clear transaction")
    func completePurchaseRacedByClearCacheDropsPreClearTransaction() async throws {
        #if !os(visionOS)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let serviceBox = Mutex<StoreKitPaywallService?>(nil)
        let clearCount = Mutex(0)
        let backend = FakeStoreKitBackend(
            products: [
                StoreKitProductMetadata(
                    id: "com.example.life",
                    displayName: "Lifetime",
                    description: "Unlock forever",
                    displayPrice: "$9.99",
                    price: 9.99,
                    productType: .nonConsumable
                )
            ],
            onCurrentEntitlements: {
                let isFirst = clearCount.withLock { c -> Bool in
                    c += 1
                    return c == 1
                }
                if isFirst {
                    serviceBox.withLock { $0 }?.clearCache()
                }
            }
        )
        let record = StoreKitTransactionRecord(
            id: 777,
            productID: "com.example.life",
            productType: .nonConsumable,
            purchaseDate: now
        )
        await backend.setNextPurchaseOutcome(.success(record))
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )
        serviceBox.withLock { $0 = service }

        let result = try await service.purchase("com.example.life")
        if case .purchased(let snapshot) = result {
            #expect(snapshot.hasPermanentLicense == false)
            #expect(snapshot.isPro == false)
        } else {
            Issue.record("expected .purchased outcome")
        }
        #endif
    }

    @Test("purchase raced by clearCache or revocation during purchase/finish never leaks or retains transaction")
    func purchaseRacedByClearCacheOrRevocationDuringPurchaseAndFinish() async throws {
        #if !os(visionOS)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let product = StoreKitProductMetadata(
            id: "com.example.life",
            displayName: "Lifetime",
            description: "Unlock forever",
            displayPrice: "$9.99",
            price: 9.99,
            productType: .nonConsumable
        )

        // 1. clearCache() during transaction.finish() drops pre-clear transaction and in-flight cache.
        do {
            let finishEntered = AsyncStream<Void>.makeStream()
            let finishGate = SleepGate()
            defer {
                finishEntered.continuation.finish()
                Task { await finishGate.release() }
            }
            let backend = FakeStoreKitBackend(products: [product])
            let tx = StoreKitTransactionRecord(
                id: 901,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now,
                finish: {
                    finishEntered.continuation.yield()
                    try? await finishGate.wait()
                }
            )
            await backend.setNextPurchaseOutcome(.success(tx))
            let service = StoreKitPaywallService(
                configuration: .lifetime(productID: "com.example.life"),
                backend: backend,
                now: { now }
            )

            let task = Task { try await service.purchase("com.example.life") }
            defer { task.cancel() }
            try await awaitSignal(finishEntered.stream)
            service.clearCache()
            await finishGate.release()

            let result = try await task.value
            guard case .purchased(let snap) = result else {
                Issue.record("expected .purchased outcome")
                return
            }
            #expect(snap.hasPermanentLicense == false)
            #expect((try await service.customerInfo()).hasPermanentLicense == false)
        }

        // 2. Revocation update + clearCache() during transaction.finish() cannot resurrect revoked tx.
        do {
            let finishEntered = AsyncStream<Void>.makeStream()
            let finishGate = SleepGate()
            let armedRevocationEval = Mutex(false)
            let revocationSeen = AsyncStream<Void>.makeStream()
            defer {
                finishEntered.continuation.finish()
                revocationSeen.continuation.finish()
                Task { await finishGate.release() }
            }
            let backend = FakeStoreKitBackend(
                products: [product],
                onCurrentEntitlements: {
                    if armedRevocationEval.withLock({ $0 }) {
                        revocationSeen.continuation.yield()
                    }
                }
            )
            let service = StoreKitPaywallService(
                configuration: .lifetime(productID: "com.example.life"),
                backend: backend,
                now: { now }
            )
            var iter = service.customerInfoStream().makeAsyncIterator()
            _ = try #require(await iter.next())

            let tx = StoreKitTransactionRecord(
                id: 905,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now,
                finish: {
                    finishEntered.continuation.yield()
                    try? await finishGate.wait()
                }
            )
            await backend.setNextPurchaseOutcome(.success(tx))

            let task = Task { try await service.purchase("com.example.life") }
            defer { task.cancel() }
            try await awaitSignal(finishEntered.stream)
            armedRevocationEval.withLock { $0 = true }
            await backend.emitTransactionUpdate(
                StoreKitTransactionRecord(
                    id: 905,
                    productID: "com.example.life",
                    productType: .nonConsumable,
                    purchaseDate: now,
                    revocationDate: now.addingTimeInterval(1)
                )
            )
            try await awaitSignal(revocationSeen.stream)
            armedRevocationEval.withLock { $0 = false }
            service.clearCache()
            await finishGate.release()

            let result = try await task.value
            guard case .purchased(let snap) = result else {
                Issue.record("expected .purchased outcome")
                return
            }
            #expect(snap.hasPermanentLicense == false)
            #expect((try await service.customerInfo()).hasPermanentLicense == false)
        }

        // 3. clearCache() during backend.purchase drops pre-clear transaction.
        do {
            let purchaseEntered = AsyncStream<Void>.makeStream()
            let purchaseGate = SleepGate()
            defer {
                purchaseEntered.continuation.finish()
                Task { await purchaseGate.release() }
            }
            let backend = FakeStoreKitBackend(
                products: [product],
                onPurchase: {
                    purchaseEntered.continuation.yield()
                    try? await purchaseGate.wait()
                }
            )
            let tx = StoreKitTransactionRecord(
                id: 909,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now
            )
            await backend.setNextPurchaseOutcome(.success(tx))
            let service = StoreKitPaywallService(
                configuration: .lifetime(productID: "com.example.life"),
                backend: backend,
                now: { now }
            )

            let task = Task { try await service.purchase("com.example.life") }
            defer { task.cancel() }
            try await awaitSignal(purchaseEntered.stream)
            service.clearCache()
            await purchaseGate.release()

            let result = try await task.value
            guard case .purchased(let snap) = result else {
                Issue.record("expected .purchased outcome")
                return
            }
            #expect(snap.hasPermanentLicense == false)
            #expect((try await service.customerInfo()).hasPermanentLicense == false)
        }
        #endif
    }

    @Test("scheduleTrialExpiryIfNeeded seeds timer from highestObservedClock on sub-tolerance rewind")
    func scheduleTrialExpirySeedsFromEffectiveTimeOnSubToleranceRewind() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(86_400)
        let clock = Mutex(expiresAt.addingTimeInterval(-10))
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let sleepDurations = Mutex<[Duration]>([])
        let gate = SleepGate()
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(1, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { duration in
                sleepDurations.withLock { $0.append(duration) }
                try await gate.wait()
            },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        #expect((try await service.customerInfo()).trial == .active(startedAt: start, expiresAt: expiresAt))

        // Step clock backward 50s (< 60s tolerance) before attaching stream: remaining must stay 10s, not 60s.
        clock.withLock { $0 = expiresAt.addingTimeInterval(-60) }
        var iter = service.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter.next())
        try await gate.waitUntilSleeping()
        #expect(sleepDurations.withLock { $0 } == [.seconds(10)])

        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(10)) }
        await gate.release()
        let expired = try #require(await iter.next())
        #expect(expired.trial == .expired(endedAt: expiresAt))
    }

    @Test(
        "live trialExpiryTask expires immediately when lastWallClock reaches expiry after forward jump and rewind"
    )
    func liveTrialExpiryTaskExpiresOnForwardJumpThenSubToleranceRewind() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiresAt = start.addingTimeInterval(7 * 86_400)
        let clock = Mutex(start)
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let kvStore = InMemoryKeyValueStore()
        _ = kvStore.setValue(start, for: .storeKitTrialStartDate)
        let sleepCount = Mutex(0)
        let gate1 = SleepGate()
        let gate2 = SleepGate()
        defer {
            Task {
                await gate1.release()
                await gate2.release()
            }
        }
        let service = StoreKitPaywallService(
            configuration: .lifetime(
                productID: "com.example.life",
                trial: .days(7, anchor: .keyValueStore(kvStore))
            ),
            backend: FakeStoreKitBackend(),
            now: { clock.withLock { $0 } },
            sleep: { _ in
                let index = sleepCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    try await gate1.wait()
                } else {
                    try await gate2.wait()
                }
            },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        _ = try #require(await iter.next())
        try await gate1.waitUntilSleeping()

        // Jump wall clock forward 6 days before waking chunk 1, so chunk 2 sleeps 1 day to reach expiry.
        clock.withLock { $0 = start.addingTimeInterval(6 * 86_400) }
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(86_400)) }
        await gate1.release()
        try await gate2.waitUntilSleeping()

        // Rewind wall clock 30s (< 60s tolerance) as chunk 2 finishes 1 day later:
        // remainingBudget is 5 days and no rollback tripped, yet lastWallClock == expiresAt -> must expire without a 3rd sleep.
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(2 * 86_400)) }
        clock.withLock { $0 = expiresAt.addingTimeInterval(-30) }
        await gate2.release()

        let expired = try #require(await iter.next())
        #expect(expired.trial == .expired(endedAt: expiresAt))
        #expect(expired.isPro == false)
        #expect(sleepCount.withLock { $0 } == 2)
    }

    @Test("superseded completePurchase returns committed snapshot and honors syncEpoch and invalidation fences")
    func completePurchaseAndEvaluateSnapshotRespectCommittedAndInvalidationFences() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        #if !os(visionOS)
        // 1. Superseded completePurchase returns the newer committed snapshot instead of stale isPro=true.
        do {
            let appTxEntered = AsyncStream<Void>.makeStream()
            let appTxGate = SleepGate()
            let revokeFinished = SleepGate()
            defer {
                appTxEntered.continuation.finish()
                Task {
                    await appTxGate.release()
                    await revokeFinished.release()
                }
            }
            let pauseOnAppTx = Mutex(false)
            let product = StoreKitProductMetadata(
                id: "com.example.monthly",
                displayName: "Monthly",
                description: "Pro monthly",
                displayPrice: "$4.99",
                price: 4.99,
                productType: .autoRenewable
            )
            let backend = FakeStoreKitBackend(
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: now.addingTimeInterval(-3600),
                    originalAppVersion: "200",
                    environment: .production,
                    originalPlatform: .iOS
                ),
                products: [product],
                onAppTransaction: {
                    let shouldPause = pauseOnAppTx.withLock { active -> Bool in
                        guard active else { return false }
                        active = false
                        return true
                    }
                    guard shouldPause else { return }
                    appTxEntered.continuation.yield()
                    try? await appTxGate.wait()
                }
            )
            let service = StoreKitPaywallService(
                configuration: .subscriptions(
                    productIDs: ["com.example.monthly"],
                    grandfather: Grandfather(iOSBuildBefore: "100")
                ),
                backend: backend,
                now: { now }
            )
            var iter = service.customerInfoStream().makeAsyncIterator()
            _ = try #require(await iter.next())

            let tx = StoreKitTransactionRecord(
                id: 801,
                productID: "com.example.monthly",
                productType: .autoRenewable,
                purchaseDate: now,
                expirationDate: now.addingTimeInterval(3600)
            )
            await backend.setNextPurchaseOutcome(.success(tx))
            pauseOnAppTx.withLock { $0 = true }

            let purchaseTask = Task { try await service.purchase("com.example.monthly") }
            defer { purchaseTask.cancel() }
            try await awaitSignal(appTxEntered.stream)

            await backend.emitTransactionUpdate(
                StoreKitTransactionRecord(
                    id: 801,
                    productID: "com.example.monthly",
                    productType: .autoRenewable,
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(3600),
                    revocationDate: now.addingTimeInterval(1),
                    finish: {
                        await revokeFinished.release()
                    }
                )
            )
            try await revokeFinished.wait(timeout: .seconds(10))
            let latestAfterRevoke = try await service.customerInfo()
            #expect(latestAfterRevoke.isPro == false)

            await appTxGate.release()
            let outcome = try await purchaseTask.value
            guard case .purchased(let purchasedSnapshot) = outcome else {
                Issue.record("expected .purchased outcome")
                return
            }
            #expect(purchasedSnapshot.isPro == false)
        }

        // 2. Mid-evaluation verified revocation during appTransaction triggers invalidationEpoch retry.
        do {
            let appTxEntered = AsyncStream<Void>.makeStream()
            let appTxGate = SleepGate()
            let finishEntered = AsyncStream<Void>.makeStream()
            let revokeFinishGate = SleepGate()
            defer {
                appTxEntered.continuation.finish()
                finishEntered.continuation.finish()
                Task {
                    await appTxGate.release()
                    await revokeFinishGate.release()
                }
            }
            let pauseNextAppTx = Mutex(false)
            let subTx = StoreKitTransactionRecord(
                id: 811,
                productID: "com.example.monthly",
                productType: .autoRenewable,
                purchaseDate: now,
                expirationDate: now.addingTimeInterval(3600)
            )
            let backend = FakeStoreKitBackend(
                entitlements: [subTx],
                appTransaction: StoreKitAppTransactionInfo(
                    originalPurchaseDate: now.addingTimeInterval(-3600),
                    originalAppVersion: "200",
                    environment: .production,
                    originalPlatform: .iOS
                ),
                onAppTransaction: {
                    let shouldPause = pauseNextAppTx.withLock { active -> Bool in
                        guard active else { return false }
                        active = false
                        return true
                    }
                    guard shouldPause else { return }
                    appTxEntered.continuation.yield()
                    try? await appTxGate.wait()
                }
            )
            let service = StoreKitPaywallService(
                configuration: .subscriptions(
                    productIDs: ["com.example.monthly"],
                    grandfather: Grandfather(iOSBuildBefore: "100")
                ),
                backend: backend,
                now: { now }
            )
            var iter = service.customerInfoStream().makeAsyncIterator()
            let initial = try #require(await iter.next())
            #expect(initial.isPro == true)

            pauseNextAppTx.withLock { $0 = true }
            let infoTask = Task { try await service.customerInfo() }
            defer { infoTask.cancel() }
            try await awaitSignal(appTxEntered.stream)

            await backend.emitTransactionUpdate(
                StoreKitTransactionRecord(
                    id: 811,
                    productID: "com.example.monthly",
                    productType: .autoRenewable,
                    purchaseDate: now,
                    expirationDate: now.addingTimeInterval(3600),
                    revocationDate: now.addingTimeInterval(1),
                    finish: {
                        finishEntered.continuation.yield()
                        try? await revokeFinishGate.wait()
                    }
                )
            )
            try await awaitSignal(finishEntered.stream)

            await appTxGate.release()
            let snapshot = try await infoTask.value
            #expect(snapshot.isPro == false)

            await backend.setEntitlements([])
            await revokeFinishGate.release()
            #expect((try await service.customerInfo()).isPro == false)
        }

        // 3. Verified in-flight purchase is preserved when currentEntitlements returns an unverified revocation.
        do {
            let product = StoreKitProductMetadata(
                id: "com.example.life",
                displayName: "Lifetime",
                description: "Unlock forever",
                displayPrice: "$9.99",
                price: 9.99,
                productType: .nonConsumable
            )
            let verifiedTx = StoreKitTransactionRecord(
                id: 821,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now
            )
            let backend = FakeStoreKitBackend(products: [product])
            await backend.setNextPurchaseOutcome(.success(verifiedTx))
            let service = StoreKitPaywallService(
                configuration: .lifetime(productID: "com.example.life"),
                backend: backend,
                now: { now }
            )

            let outcome = try await service.purchase("com.example.life")
            guard case .purchased(let initialSnapshot) = outcome else {
                Issue.record("expected .purchased outcome")
                return
            }
            #expect(initialSnapshot.hasPermanentLicense == true)

            await backend.setEntitlements([
                StoreKitTransactionRecord(
                    id: 821,
                    productID: "com.example.life",
                    productType: .nonConsumable,
                    purchaseDate: now,
                    revocationDate: now.addingTimeInterval(1),
                    isVerified: false,
                    verificationFailureReason: "Tampered JWS"
                )
            ])
            let afterUnverified = try await service.customerInfo()
            #expect(afterUnverified.hasPermanentLicense == true)
        }
        #endif

        // 4. Verified revocation recorded in invalidatedPurchasedTransactionIDs filters stale pre-revocation entitlements.
        do {
            let evalEntered = AsyncStream<Void>.makeStream()
            let evalGate = SleepGate()
            let finishStarted = AsyncStream<Void>.makeStream()
            let revokeFinishGate = SleepGate()
            defer {
                evalEntered.continuation.finish()
                finishStarted.continuation.finish()
                Task {
                    await evalGate.release()
                    await revokeFinishGate.release()
                }
            }
            let pauseNextEval = Mutex(false)
            let tx = StoreKitTransactionRecord(
                id: 831,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now
            )
            let backend = FakeStoreKitBackend(
                entitlements: [tx],
                onCurrentEntitlements: {
                    let shouldPause = pauseNextEval.withLock { active -> Bool in
                        guard active else { return false }
                        active = false
                        return true
                    }
                    guard shouldPause else { return }
                    evalEntered.continuation.yield()
                    try? await evalGate.wait()
                }
            )
            let service = StoreKitPaywallService(
                configuration: .lifetime(productID: "com.example.life"),
                backend: backend,
                now: { now }
            )
            var iter = service.customerInfoStream().makeAsyncIterator()
            let initial = try #require(await iter.next())
            #expect(initial.hasPermanentLicense == true)

            pauseNextEval.withLock { $0 = true }
            let readTask = Task { try await service.customerInfo() }
            defer { readTask.cancel() }
            try await awaitSignal(evalEntered.stream)

            await backend.emitTransactionUpdate(
                StoreKitTransactionRecord(
                    id: 831,
                    productID: "com.example.life",
                    productType: .nonConsumable,
                    purchaseDate: now,
                    revocationDate: now.addingTimeInterval(1),
                    finish: {
                        finishStarted.continuation.yield()
                        try? await revokeFinishGate.wait()
                    }
                )
            )
            try await awaitSignal(finishStarted.stream)

            await evalGate.release()
            let readSnapshot = try await readTask.value
            #expect(readSnapshot.hasPermanentLicense == false)

            await backend.setEntitlements([])
            await revokeFinishGate.release()
            #expect((try await service.customerInfo()).hasPermanentLicense == false)
        }
    }

    @Test("clearCache preserves invalidated transaction IDs against lagging currentEntitlements")
    func clearCacheDoesNotResurrectRevokedEntitlementFromLaggingCurrentEntitlements() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let staleTx = StoreKitTransactionRecord(
            id: 841,
            productID: "com.example.life",
            productType: .nonConsumable,
            purchaseDate: now
        )
        let backend = FakeStoreKitBackend(entitlements: [staleTx])
        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        var iter = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iter.next())
        #expect(initial.hasPermanentLicense == true)

        // 1. Mid-finish() clearCache() while currentEntitlements() still returns stale pre-revocation tx.
        let finishEntered = AsyncStream<Void>.makeStream()
        let revokeFinishGate = SleepGate()
        defer {
            finishEntered.continuation.finish()
            Task { await revokeFinishGate.release() }
        }
        await backend.emitTransactionUpdate(
            StoreKitTransactionRecord(
                id: 841,
                productID: "com.example.life",
                productType: .nonConsumable,
                purchaseDate: now,
                revocationDate: now.addingTimeInterval(1),
                finish: {
                    finishEntered.continuation.yield()
                    try? await revokeFinishGate.wait()
                }
            )
        )
        try await awaitSignal(finishEntered.stream)
        service.clearCache()
        await revokeFinishGate.release()

        #expect((try await service.customerInfo()).hasPermanentLicense == false)

        // 2. Post-revocation clearCache() while currentEntitlements() still lags must also stay un-entitled.
        service.clearCache()
        #expect((try await service.customerInfo()).hasPermanentLicense == false)
        var iter2 = service.customerInfoStream().makeAsyncIterator()
        let seeded = try #require(await iter2.next())
        #expect(seeded.hasPermanentLicense == false)
    }

    #if !os(visionOS)
    @Test("cancelled purchase after transaction.finish() throws CancellationError and broadcasts entitlement")
    func cancelledPurchaseAfterFinishStillBroadcasts() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let finishEntered = AsyncStream<Void>.makeStream()
        let finishGate = SleepGate()
        defer {
            finishEntered.continuation.finish()
            Task { await finishGate.release() }
        }
        let backend = FakeStoreKitBackend(entitlements: [])
        let tx = StoreKitTransactionRecord(
            id: 901,
            productID: "com.example.life",
            productType: .nonConsumable,
            purchaseDate: now,
            finish: {
                finishEntered.continuation.yield()
                try? await finishGate.wait()
            }
        )
        await backend.setNextPurchaseOutcome(.success(tx))

        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iterator.next())
        #expect(initial.hasPermanentLicense == false)

        let purchaseTask = Task { try await service.purchase("com.example.life") }
        try await awaitSignal(finishEntered.stream)
        purchaseTask.cancel()
        await finishGate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await purchaseTask.value
        }

        let unlocked = try #require(await iterator.next())
        #expect(unlocked.hasPermanentLicense == true)
    }

    @Test("cancelled purchase raced by clearCache() does not broadcast pre-clear transaction")
    func cancelledPurchaseWithClearCacheDoesNotBroadcast() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let finishEntered = AsyncStream<Void>.makeStream()
        let finishGate = SleepGate()
        defer {
            finishEntered.continuation.finish()
            Task { await finishGate.release() }
        }
        let backend = FakeStoreKitBackend(entitlements: [])
        let tx = StoreKitTransactionRecord(
            id: 902,
            productID: "com.example.life",
            productType: .nonConsumable,
            purchaseDate: now,
            finish: {
                finishEntered.continuation.yield()
                try? await finishGate.wait()
            }
        )
        await backend.setNextPurchaseOutcome(.success(tx))

        let service = StoreKitPaywallService(
            configuration: .lifetime(productID: "com.example.life"),
            backend: backend,
            now: { now }
        )

        var iterator = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iterator.next())
        #expect(initial.hasPermanentLicense == false)

        let purchaseTask = Task { try await service.purchase("com.example.life") }
        try await awaitSignal(finishEntered.stream)
        purchaseTask.cancel()
        service.clearCache()
        await finishGate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await purchaseTask.value
        }

        // Give any stray reconciliation task a chance to run, then confirm state stayed un-entitled.
        try await Task.sleep(for: .milliseconds(30))
        let postClear = try await service.customerInfo()
        #expect(postClear.hasPermanentLicense == false)
    }

    @Test("completePurchase returns latestCommittedSnapshot when superseded by a concurrent newer evaluation")
    func completePurchaseReturnsLatestCommittedSnapshotWhenSuperseded() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let appTxEntered = AsyncStream<Void>.makeStream()
        let appTxGate = SleepGate()
        defer { Task { await appTxGate.release() } }
        let shouldPauseAppTx = Mutex(false)

        let backend = FakeStoreKitBackend(
            onAppTransaction: {
                let pause = shouldPauseAppTx.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                guard pause else { return }
                appTxEntered.continuation.yield(())
                try? await appTxGate.wait()
            }
        )
        let config = StoreKitPaywallConfiguration {
            Subscription("com.example.monthly")
            Lifetime("com.example.lifetime")
            Grandfather(iOSBuildBefore: "100", macOSVersionBefore: "2.0")
        }
        let service = StoreKitPaywallService(
            configuration: config,
            backend: backend,
            now: { now }
        )

        // Attach a stream subscriber and drain its initial .free snapshot before arming the pause.
        var iterator = service.customerInfoStream().makeAsyncIterator()
        let initial = try #require(await iterator.next())
        #expect(initial == .free)

        let monthlyTx = StoreKitTransactionRecord(
            id: 501,
            productID: "com.example.monthly",
            productType: .autoRenewable,
            purchaseDate: now,
            expirationDate: now.addingTimeInterval(30 * 86_400)
        )
        let lifetimeTx = StoreKitTransactionRecord(
            id: 502,
            productID: "com.example.lifetime",
            productType: .nonConsumable,
            purchaseDate: now
        )
        await backend.setNextPurchaseOutcome(.success(monthlyTx))
        shouldPauseAppTx.withLock { $0 = true }

        let purchaseTask = Task { try await service.purchase("com.example.monthly") }
        try await awaitSignal(appTxEntered.stream)

        // A concurrent newer evaluation commits both subscription and lifetime before completePurchase resumes.
        await backend.setEntitlements([monthlyTx, lifetimeTx])
        let newer = try await service.customerInfo()
        let expected = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        #expect(newer == expected)

        let streamed = try #require(await iterator.next())
        #expect(streamed == expected)

        // Release completePurchase's older evaluation (which only saw monthlyTx without lifetimeTx).
        await appTxGate.release()
        let result = try await purchaseTask.value
        guard case .purchased(let purchasedSnapshot) = result else {
            Issue.record("Expected .purchased, got \(result)")
            return
        }
        #expect(purchasedSnapshot == expected)
    }
    #endif
}

// MARK: - Test doubles

private actor FakeStoreKitBackend: StoreKitBackend {
    private var entitlements: [StoreKitTransactionRecord]
    private var appTx: StoreKitAppTransactionInfo?
    private var catalog: [StoreKitProductMetadata]
    private var gracePeriodProductIDs: Set<String>
    private var gracePeriodGroupIDs: Set<String>
    private var gracePeriodError: (any Error)?
    private var onCurrentEntitlements: (@Sendable () async -> Void)?
    private var onAppTransaction: (@Sendable () async -> Void)?
    private var appTransactionProvider: (@Sendable () -> StoreKitAppTransactionInfo?)?
    private var onGracePeriodCheck: (@Sendable () async -> Void)?
    private var onPurchase: (@Sendable () async -> Void)?
    private var nextPurchaseOutcome: StoreKitBackendPurchaseOutcome = .userCancelled
    private let updateContinuations = Mutex<[UUID: AsyncStream<StoreKitTransactionRecord>.Continuation]>([:])
    private let statusContinuations = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])
    private(set) var syncCount = 0
    private(set) var gracePeriodCheckCount = 0
    private(set) var lastGracePeriodGroupIDs: Set<String> = []
    private(set) var productsCallCount = 0

    init(
        entitlements: [StoreKitTransactionRecord] = [],
        appTransaction: StoreKitAppTransactionInfo? = nil,
        products: [StoreKitProductMetadata] = [],
        gracePeriodProductIDs: Set<String> = [],
        gracePeriodGroupIDs: Set<String> = [],
        onCurrentEntitlements: (@Sendable () async -> Void)? = nil,
        onAppTransaction: (@Sendable () async -> Void)? = nil,
        appTransactionProvider: (@Sendable () -> StoreKitAppTransactionInfo?)? = nil,
        onGracePeriodCheck: (@Sendable () async -> Void)? = nil,
        onPurchase: (@Sendable () async -> Void)? = nil
    ) {
        self.entitlements = entitlements
        self.appTx = appTransaction
        self.catalog = products
        self.gracePeriodProductIDs = gracePeriodProductIDs
        self.gracePeriodGroupIDs = gracePeriodGroupIDs
        self.onCurrentEntitlements = onCurrentEntitlements
        self.onAppTransaction = onAppTransaction
        self.appTransactionProvider = appTransactionProvider
        self.onGracePeriodCheck = onGracePeriodCheck
        self.onPurchase = onPurchase
    }

    func setEntitlements(_ records: [StoreKitTransactionRecord]) {
        entitlements = records
    }

    func setAppTransaction(_ info: StoreKitAppTransactionInfo?) {
        appTx = info
    }

    func setNextPurchaseOutcome(_ outcome: StoreKitBackendPurchaseOutcome) {
        nextPurchaseOutcome = outcome
    }

    func setGracePeriodGroupIDs(_ groupIDs: Set<String>) {
        gracePeriodGroupIDs = groupIDs
    }

    func setGracePeriodError(_ error: (any Error)?) {
        gracePeriodError = error
    }

    func emitTransactionUpdate(_ record: StoreKitTransactionRecord) {
        let targets = updateContinuations.withLock { Array($0.values) }
        for continuation in targets {
            continuation.yield(record)
        }
    }

    func emitSubscriptionStatusUpdate() {
        let targets = statusContinuations.withLock { Array($0.values) }
        for continuation in targets {
            continuation.yield(())
        }
    }

    func currentEntitlements() async -> [StoreKitTransactionRecord] {
        await onCurrentEntitlements?()
        return entitlements
    }

    nonisolated func transactionUpdates() -> AsyncStream<StoreKitTransactionRecord> {
        let id = UUID()
        return AsyncStream { continuation in
            self.updateContinuations.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.updateContinuations.withLock { $0[id] = nil }
            }
        }
    }

    nonisolated func subscriptionStatusUpdates() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            self.statusContinuations.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.statusContinuations.withLock { $0[id] = nil }
            }
        }
    }

    func appTransaction() async -> StoreKitAppTransactionInfo? {
        await onAppTransaction?()
        return appTransactionProvider?() ?? appTx
    }

    func isInBillingGracePeriod(
        for productIDs: Set<String>,
        groupIDs: Set<String>,
        now _: Date
    ) async throws -> Bool {
        await onGracePeriodCheck?()
        gracePeriodCheckCount += 1
        lastGracePeriodGroupIDs = groupIDs
        if let gracePeriodError {
            throw gracePeriodError
        }
        guard !groupIDs.isEmpty else { return false }
        if !gracePeriodGroupIDs.isEmpty {
            return !gracePeriodGroupIDs.isDisjoint(with: groupIDs)
        }
        return !gracePeriodProductIDs.isDisjoint(with: productIDs)
    }

    func products(for ids: Set<String>) async throws -> [StoreKitProductMetadata] {
        productsCallCount += 1
        return catalog.filter { ids.contains($0.id) }
    }

    #if !os(visionOS)
    func purchase(productID: String) async throws -> StoreKitBackendPurchaseOutcome {
        await onPurchase?()
        return nextPurchaseOutcome
    }
    #endif

    #if canImport(UIKit) && !os(watchOS)
    func purchase(
        productID: String,
        confirmIn scene: UIScene
    ) async throws -> StoreKitBackendPurchaseOutcome {
        await onPurchase?()
        return nextPurchaseOutcome
    }
    #endif

    func sync() async throws {
        syncCount += 1
    }
}

private struct TimeoutError: Error {}

private func waitForCondition(
    timeout: Duration = .seconds(10),
    _ predicate: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else {
            throw TimeoutError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func awaitSignal(
    _ stream: AsyncStream<Void>,
    timeout: Duration = .seconds(10)
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else {
                throw TimeoutError()
            }
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw TimeoutError()
        }
        defer { group.cancelAll() }
        _ = try await group.next()
    }
}

private actor SleepGate {
    private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var released = false

    func wait() async throws {
        if released { return }
        let sleeperID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if released {
                    continuation.resume()
                    return
                }
                sleepers[sleeperID] = continuation
                for waiter in waiters.values {
                    waiter.resume()
                }
                waiters.removeAll()
            }
        } onCancel: {
            Task { await self.cancelSleeper(id: sleeperID) }
        }
    }

    func waitUntilSleeping(timeout: Duration = .seconds(10)) async throws {
        if !sleepers.isEmpty || released { return }
        let waiterID = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.waitForSleeper(id: waiterID)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimeoutError()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func waitForSleeper(id waiterID: UUID) async throws {
        if !sleepers.isEmpty || released { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !sleepers.isEmpty || released {
                    continuation.resume()
                    return
                }
                waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    func wait(timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.wait()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimeoutError()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    func release() {
        released = true
        for sleeper in sleepers.values {
            sleeper.resume()
        }
        sleepers.removeAll()
        for waiter in waiters.values {
            waiter.resume()
        }
        waiters.removeAll()
    }

    private func cancelSleeper(id sleeperID: UUID) {
        sleepers.removeValue(forKey: sleeperID)?.resume(throwing: CancellationError())
    }

    private func cancelWaiter(id waiterID: UUID) {
        waiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
    }
}

private final class FinishTracker: Sendable {
    private let ids = Mutex<[UInt64]>([])
    var finishedIDs: [UInt64] { ids.withLock { $0 } }
    func record(_ id: UInt64) { ids.withLock { $0.append(id) } }
}

private final class LockableStore: SecureKeyValueStore {
    private let backing = InMemoryKeyValueStore()
    private let locked = Mutex(false)
    private let unreadableKeys = Mutex<Set<String>>([])
    private let lookups = Mutex<[String: Int]>([:])

    var isLocked: Bool {
        get { locked.withLock { $0 } }
        set { locked.withLock { $0 = newValue } }
    }

    func setUnreadable(_ unreadable: Bool, for keyName: String) {
        unreadableKeys.withLock {
            if unreadable {
                _ = $0.insert(keyName)
            } else {
                $0.remove(keyName)
            }
        }
    }

    func lookupCount(for keyName: String) -> Int {
        lookups.withLock { $0[keyName, default: 0] }
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        lookups.withLock { $0[key.name, default: 0] += 1 }
        if isLocked || unreadableKeys.withLock({ $0.contains(key.name) }) {
            return .unreadable
        }
        return backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.contains(key)
    }
}

private final class FaultyTrialStore: SecureKeyValueStore, @unchecked Sendable {
    private let backing = InMemoryKeyValueStore()
    private let lock = NSLock()
    var undecodableKeys: Set<String> = []
    var failWriteKeys: Set<String> = []
    private var writeCounts: [String: Int] = [:]

    func writeCount(for keyName: String) -> Int {
        lock.withLock { writeCounts[keyName, default: 0] }
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        let isUndecodable = lock.withLock { undecodableKeys.contains(key.name) }
        if isUndecodable {
            return .undecodable(Data([0xFF]))
        }
        return backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        let shouldFail = lock.withLock {
            if failWriteKeys.contains(key.name) {
                return true
            }
            writeCounts[key.name, default: 0] += 1
            return false
        }
        if shouldFail { return false }
        return backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        backing.contains(key)
    }
}
#endif
