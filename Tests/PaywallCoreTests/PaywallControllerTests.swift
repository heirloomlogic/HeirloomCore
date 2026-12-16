//
//  PaywallControllerTests.swift
//  PaywallCoreTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import PaywallCore

@Suite("PaywallController")
@MainActor
struct PaywallControllerTests {
    @Test("hydrates initial snapshot synchronously from SecureKeyValueStore")
    func synchronousHydration() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: true, cachedAt: now),
            for: .lastKnownEntitlement
        )

        let controller = PaywallController(
            service: MockPaywallService(),
            hydratedFrom: store,
            now: now.addingTimeInterval(60)
        )

        #expect(controller.isPro == true)
        #expect(controller.hasPermanentLicense == true)
        #expect(controller.isPaid == true)
        #expect(controller.isGateSatisfied == true)
    }

    @Test("startObserving is idempotent and delivers stream snapshots until stopObserving")
    func streamObservation() async throws {
        let streamHolder = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let streamCount = Mutex(0)
        let service = StreamControllingPaywallService {
            streamCount.withLock { $0 += 1 }
            return AsyncStream { continuation in
                streamHolder.withLock { $0 = continuation }
            }
        }
        let controller = PaywallController(service: service, openURL: { _ in })

        controller.startObserving()
        controller.startObserving()

        // Allow task to start and open the stream once.
        for _ in 0..<50 where streamHolder.withLock({ $0 }) == nil {
            await Task.yield()
        }
        #expect(streamCount.withLock { $0 } == 1)

        let continuation = try #require(streamHolder.withLock { $0 })
        continuation.yield(EntitlementSnapshot(isPro: true, source: .live))
        for _ in 0..<50 where !controller.isPro {
            await Task.yield()
        }
        #expect(controller.isPro == true)

        controller.stopObserving()
        continuation.finish()
    }

    @Test("refresh surfaces errors and request/dismiss manage presentation")
    func refreshErrorAndPresentation() async {
        struct OfflineError: Error, LocalizedError {
            var errorDescription: String? { "offline" }
        }
        let shouldFail = Mutex(true)
        let refreshCalls = Mutex(0)
        let service = CallbackPaywallService(
            onCustomerInfo: {
                refreshCalls.withLock { $0 += 1 }
                if shouldFail.withLock({ $0 }) {
                    throw OfflineError()
                }
                return EntitlementSnapshot(isPro: true)
            },
            onRestore: {
                EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
            }
        )

        let openedURLs = Mutex<[URL]>([])
        let controller = PaywallController(
            service: service,
            openURL: { url in openedURLs.withLock { $0.append(url) } }
        )

        controller.request(reason: "feature")
        #expect(controller.isPresented == true)
        #expect(controller.requestedReason == "feature")

        await controller.refresh()
        #expect(controller.isLoading == false)
        #expect(controller.error == "offline")
        #expect(controller.isPro == false)

        shouldFail.withLock { $0 = false }
        controller.dismiss()
        #expect(controller.isPresented == false)
        #expect(controller.requestedReason == nil)

        for _ in 0..<100 where !controller.isPro {
            await Task.yield()
        }
        #expect(controller.isPro == true)
        #expect(controller.error == nil)

        await controller.openManageSubscriptions()
        #expect(openedURLs.withLock { $0.count } == 1)

        await controller.restore()
        #expect(controller.hasPermanentLicense == true)

        controller.reset()
        #expect(controller.snapshot == .free)
        #expect(controller.isPro == false)
        #expect(controller.hasPermanentLicense == false)
        #expect(controller.isLoading == false)
        #expect(controller.error == nil)
        #expect(controller.requestedReason == nil)
    }

    @Test("older refresh completing after newer restore cannot clobber newer entitlement")
    func restoreSupersedesStaleRefresh() async throws {
        let gate = AsyncGate()
        let service = CallbackPaywallService(
            onCustomerInfo: {
                await gate.wait()
                return .free
            },
            onRestore: {
                EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        let staleRefresh = Task {
            await controller.refresh()
        }
        await gate.waitUntilParked()

        await controller.restore()
        #expect(controller.hasPermanentLicense == true)

        await gate.release()
        await staleRefresh.value
        #expect(controller.hasPermanentLicense == true)
    }

    @Test("purchase tokens enforce single-flight mutual exclusion with restore and redemption and survive reset")
    func purchaseTokenCoordinationAndMutualExclusion() async throws {
        let restoreGate = AsyncGate()
        let restoreCalls = Mutex(0)
        let openedURLs = Mutex<[URL]>([])
        let service = CallbackPaywallService(
            onCustomerInfo: { .free },
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(
            service: service,
            openURL: { url in
                openedURLs.withLock { $0.append(url) }
                return true
            }
        )

        #expect(controller.isPurchasing == false)
        #expect(controller.isBusy == false)

        // Single-flight purchase token blocks concurrent purchase, restore, and offer-code redemption.
        let token1 = try #require(controller.beginPurchasing())
        #expect(controller.isPurchasing == true)
        #expect(controller.isBusy == true)
        #expect(controller.isActivePurchase(token1) == true)
        #expect(controller.beginPurchasing() == nil)

        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 0)

        let openedWhilePurchasing = await controller.openRedeemCode(appID: "123", code: "PROMO")
        #expect(openedWhilePurchasing == false)
        #expect(openedURLs.withLock { $0 }.isEmpty)

        let redemptionOutcome = await controller.performOfferCodeRedemption {
            Issue.record("Offer-code redemption must not present while purchasing")
            return .redeemed(productID: nil, finish: nil)
        }
        guard case .cancelled = redemptionOutcome else {
            Issue.record("Expected .cancelled outcome while purchasing")
            return
        }

        // Reset invalidates token1 without allowing stale endPurchasing to clear a newer purchase.
        controller.reset()
        #expect(controller.isPurchasing == false)
        #expect(controller.isActivePurchase(token1) == false)

        let token2 = try #require(controller.beginPurchasing())
        #expect(controller.endPurchasing(token1) == false)
        #expect(controller.isPurchasing == true)
        #expect(controller.isActivePurchase(token2) == true)
        #expect(controller.endPurchasing(token2) == true)
        #expect(controller.isPurchasing == false)
        #expect(controller.isBusy == false)

        // Active redemption blocks both purchase and restore.
        let redeemToken = controller.beginRedeemingCode()
        #expect(controller.isBusy == true)
        #expect(controller.beginPurchasing() == nil)
        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 0)
        controller.endRedeemingCode(redeemToken)

        // Active restore blocks purchase until restore finishes.
        let restoreTask = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        #expect(controller.isRestoring == true)
        #expect(controller.isBusy == true)
        #expect(controller.beginPurchasing() == nil)

        await restoreGate.release()
        await restoreTask.value
        #expect(controller.isRestoring == false)
        #expect(controller.isPro == true)
        let token3 = try #require(controller.beginPurchasing())
        #expect(controller.endPurchasing(token3) == true)
    }

    @Test("applyPurchasedSnapshot updates entitlements, notifies observers, and conditionally dismisses")
    func applyPurchasedSnapshotAndObservers() {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        var observed: [(EntitlementSnapshot, EntitlementSnapshot)] = []
        let observerID = controller.addSnapshotObserver { previous, current in
            observed.append((previous, current))
        }

        // Unpaid app-level reverse trial does not auto-dismiss paywall.
        controller.request(reason: "upgrade")
        let reverseTrial = EntitlementSnapshot(
            isPro: false,
            hasPermanentLicense: false,
            trial: .active(
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                expiresAt: Date(timeIntervalSince1970: 1_700_086_400)
            )
        )
        controller.applyPurchasedSnapshot(reverseTrial, dismissIfUnlocked: true)
        #expect(controller.snapshot == reverseTrial)
        #expect(controller.isPresented == true)
        #expect(observed.count == 1)

        // Paid purchase unlocks and dismisses when requested.
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        controller.applyPurchasedSnapshot(paid, dismissIfUnlocked: true)
        #expect(controller.snapshot == paid)
        #expect(controller.isPresented == false)
        #expect(observed.count == 2)
        #expect(observed[1].0 == reverseTrial)
        #expect(observed[1].1 == paid)

        // Removed observer receives no further callbacks.
        controller.removeSnapshotObserver(observerID)
        controller.request(reason: "settings")
        controller.applyPurchasedSnapshot(paid, dismissIfUnlocked: false)
        #expect(controller.isPresented == true)
        #expect(observed.count == 2)
    }

    @Test("isBusy stays true while restore is still active after a live stream update clears isLoading")
    func isBusyStaysTrueWhileRestoreActiveAfterStreamResolves() async throws {
        let restoreGate = AsyncGate()
        let streamHolder = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let service = StreamAndRestorePaywallService(
            onRestore: {
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true)
            },
            makeStream: {
                AsyncStream { continuation in
                    streamHolder.withLock { $0 = continuation }
                }
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        controller.startObserving()
        for _ in 0..<50 where streamHolder.withLock({ $0 }) == nil {
            await Task.yield()
        }

        let restoreTask = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        #expect(controller.isRestoring == true)
        #expect(controller.isLoading == true)
        #expect(controller.isBusy == true)

        // Live stream update clears isLoading while restore is still suspended.
        let continuation = try #require(streamHolder.withLock { $0 })
        continuation.yield(EntitlementSnapshot(isPro: false, source: .live))
        for _ in 0..<50 where controller.isLoading {
            await Task.yield()
        }
        #expect(controller.isLoading == false)
        #expect(controller.isRestoring == true)
        #expect(controller.isBusy == true)
        #expect(controller.beginPurchasing() == nil)

        await restoreGate.release()
        await restoreTask.value
        #expect(controller.isRestoring == false)
        #expect(controller.isBusy == false)
        let token = try #require(controller.beginPurchasing())
        #expect(controller.endPurchasing(token) == true)

        controller.stopObserving()
        continuation.finish()
    }
}

private struct StreamAndRestorePaywallService: PaywallService {
    let onRestore: @Sendable () async throws -> EntitlementSnapshot
    let makeStream: @Sendable () -> AsyncStream<EntitlementSnapshot>
    func customerInfo() async throws -> EntitlementSnapshot { .free }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { makeStream() }
    func restorePurchases() async throws -> EntitlementSnapshot { try await onRestore() }
}

private actor AsyncGate {
    private var parked: CheckedContinuation<Void, Never>?
    private var parkedSignal: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                parked = continuation
                parkedSignal?.resume()
                parkedSignal = nil
            }
        }
    }

    func waitUntilParked() async {
        if parked != nil || released { return }
        await withCheckedContinuation { continuation in
            if parked != nil || released {
                continuation.resume()
            } else {
                parkedSignal = continuation
            }
        }
    }

    func release() {
        released = true
        parked?.resume()
        parked = nil
        parkedSignal?.resume()
        parkedSignal = nil
    }
}

private struct StreamControllingPaywallService: PaywallService {
    let makeStream: @Sendable () -> AsyncStream<EntitlementSnapshot>
    func customerInfo() async throws -> EntitlementSnapshot { .free }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { makeStream() }
    func restorePurchases() async throws -> EntitlementSnapshot { .free }
}

private struct CallbackPaywallService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot
    let onRestore: @Sendable () async throws -> EntitlementSnapshot
    func customerInfo() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot { try await onRestore() }
}
