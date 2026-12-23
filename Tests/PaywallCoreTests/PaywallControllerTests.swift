//
//  PaywallControllerTests.swift
//  PaywallCoreTests
//

import Foundation
import KeyValueStorage
import Observation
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

    @Test("pre-cancelled restore and refresh preserve error and skip service calls")
    func preCancelledRestoreAndRefreshPreserveError() async {
        struct OfflineError: Error, LocalizedError {
            var errorDescription: String? { "offline" }
        }
        let refreshCalls = Mutex(0)
        let restoreCalls = Mutex(0)
        let service = CallbackPaywallService(
            onCustomerInfo: {
                refreshCalls.withLock { $0 += 1 }
                throw OfflineError()
            },
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        await controller.refresh()
        #expect(controller.error == "offline")
        #expect(refreshCalls.withLock { $0 } == 1)

        let cancelledRestoreTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.restore()
        }
        await cancelledRestoreTask.value
        #expect(controller.error == "offline")
        #expect(restoreCalls.withLock { $0 } == 0)
        #expect(controller.isRestoring == false)
        #expect(controller.isLoading == false)
        #expect(controller.isBusy == false)

        let cancelledRefreshTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.refresh()
        }
        await cancelledRefreshTask.value
        #expect(controller.error == "offline")
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isLoading == false)
        #expect(controller.isBusy == false)
    }

    @Test("active restore blocks duplicate restore and offer-code redemption including after stream clears isLoading")
    func activeRestoreBlocksDuplicateRestoreAndOfferCodeRedemption() async throws {
        struct RefreshFailedError: Error, LocalizedError {
            var errorDescription: String? { "refresh-failed" }
        }
        let restoreGate = AsyncGate()
        let restoreCalls = Mutex(0)
        let openedURLs = Mutex<[URL]>([])
        let streamHolder = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let service = CallbackStreamPaywallService(
            onCustomerInfo: {
                throw RefreshFailedError()
            },
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true)
            },
            makeStream: {
                AsyncStream { continuation in
                    streamHolder.withLock { $0 = continuation }
                }
            }
        )
        let controller = PaywallController(
            service: service,
            openURL: { url in
                openedURLs.withLock { $0.append(url) }
                return true
            }
        )
        controller.startObserving()
        for _ in 0..<50 where streamHolder.withLock({ $0 }) == nil {
            await Task.yield()
        }

        let firstRestore = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        #expect(controller.isRestoring == true)
        #expect(restoreCalls.withLock { $0 } == 1)

        // Duplicate restore and redemption fail while isLoading and isRestoring are true.
        await controller.refresh()
        #expect(controller.error == "refresh-failed")

        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 1)
        #expect(controller.error == "refresh-failed")

        let blockedOpenWhileLoading = await controller.openRedeemCode(appID: "123", code: "PROMO")
        #expect(blockedOpenWhileLoading == false)
        #expect(openedURLs.withLock { $0 }.isEmpty)
        #expect(controller.isRedeemingCode == false)
        #expect(controller.isAwaitingExternalRedemption == false)

        let blockedOutcomeWhileLoading = await controller.performOfferCodeRedemption {
            Issue.record("Offer-code redemption must not present while restore is loading")
            return .redeemed(productID: nil, finish: nil)
        }
        guard case .cancelled = blockedOutcomeWhileLoading else {
            Issue.record("Expected .cancelled outcome while restore is in flight")
            return
        }

        // Live stream update clears isLoading while restore remains suspended.
        let continuation = try #require(streamHolder.withLock { $0 })
        continuation.yield(EntitlementSnapshot(isPro: false, source: .live))
        for _ in 0..<50 where controller.isLoading {
            await Task.yield()
        }
        #expect(controller.isLoading == false)
        #expect(controller.isRestoring == true)
        #expect(controller.isBusy == true)

        // Duplicate restore and offer-code redemption remain blocked while isRestoring is true.
        await controller.refresh()
        #expect(controller.error == "refresh-failed")
        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 1)
        #expect(controller.error == "refresh-failed")

        let blockedOpenPostStream = await controller.openRedeemCode(appID: "123", code: "PROMO")
        #expect(blockedOpenPostStream == false)
        #expect(openedURLs.withLock { $0 }.isEmpty)
        #expect(controller.isRedeemingCode == false)
        #expect(controller.isAwaitingExternalRedemption == false)

        let blockedOutcomePostStream = await controller.performOfferCodeRedemption {
            Issue.record("Offer-code redemption must not present while restore is still active")
            return .redeemed(productID: nil, finish: nil)
        }
        guard case .cancelled = blockedOutcomePostStream else {
            Issue.record("Expected .cancelled outcome while isRestoring is true")
            return
        }

        // Once the outranked restore finishes, a subsequent restore runs and succeeds.
        await restoreGate.release()
        await firstRestore.value
        #expect(controller.isRestoring == false)
        #expect(controller.isBusy == false)
        #expect(controller.isPro == false)

        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 2)
        #expect(controller.isPro == true)

        controller.stopObserving()
        continuation.finish()
    }

    @Test("startRestore flips busy state synchronously, supports mutual exclusion, cancellation, and reset")
    func startRestoreSynchronousSemantics() async throws {
        struct OfflineError: Error, LocalizedError {
            var errorDescription: String? { "offline" }
        }
        let restoreGate = AsyncGate()
        let shouldFailRefresh = Mutex(true)
        let restoreCalls = Mutex(0)
        let service = CallbackPaywallService(
            onCustomerInfo: {
                if shouldFailRefresh.withLock({ $0 }) {
                    throw OfflineError()
                }
                return .free
            },
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        await controller.refresh()
        #expect(controller.error == "offline")

        // 1. Pre-cancelled caller rejects synchronously without clearing error or setting flags.
        let preCancelledResult = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return controller.startRestore()
        }.value
        #expect(preCancelledResult == nil)
        #expect(controller.error == "offline")
        #expect(controller.isRestoring == false)
        #expect(restoreCalls.withLock { $0 } == 0)

        // 2. startRestore flips flags synchronously and rejects same-turn duplicates and purchases.
        let restoreTask = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)
        #expect(controller.isLoading == true)
        #expect(controller.isBusy == true)
        #expect(controller.error == nil)
        #expect(controller.startRestore() == nil)
        #expect(controller.beginPurchasing() == nil)

        await restoreGate.waitUntilParked()
        await restoreGate.release()
        await restoreTask.value
        #expect(controller.isRestoring == false)
        #expect(controller.isLoading == false)
        #expect(controller.isBusy == false)
        #expect(controller.hasPermanentLicense == true)
        #expect(restoreCalls.withLock { $0 } == 1)

        // 3. Cancelling the launched task before it starts skips service.restorePurchases() and clears flags.
        let cancelledLaunch = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)
        cancelledLaunch.cancel()
        await cancelledLaunch.value
        #expect(controller.isRestoring == false)
        #expect(controller.isLoading == false)
        #expect(controller.isBusy == false)
        #expect(restoreCalls.withLock { $0 } == 1)

        // 4. reset() before the launched task starts prevents stale execution against a newer restore.
        let staleLaunch = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)
        controller.reset()
        #expect(controller.isRestoring == false)

        let freshLaunch = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)
        await staleLaunch.value
        await freshLaunch.value
        #expect(controller.isRestoring == false)
        #expect(controller.hasPermanentLicense == true)
        #expect(restoreCalls.withLock { $0 } == 2)
    }

    @Test("applyPurchasedSnapshot persists into ResilientPaywallService cache and honors clearCache fences")
    func applyPurchasedSnapshotPersistsAndHonorsClearCacheFence() async throws {
        struct OfflineError: Error {}
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        let base = CallbackPaywallService(
            onCustomerInfo: { throw OfflineError() },
            onRestore: { throw OfflineError() }
        )
        let resilient = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 1,
            now: { now }
        )
        let controller = PaywallController(
            service: resilient,
            hydratedFrom: store,
            now: now,
            openURL: { _ in }
        )

        // Direct applyPurchasedSnapshot persists synchronously into ResilientPaywallService's cache.
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        controller.request(reason: "onboarding")
        controller.applyPurchasedSnapshot(paid, dismissIfUnlocked: true)
        #expect(controller.snapshot == paid)
        #expect(controller.isPresented == false)

        let hydrated = ResilientPaywallService.cachedSnapshot(from: store, now: now)
        #expect(hydrated?.hasPermanentLicense == true)
        #expect(hydrated?.isPro == true)

        // Pre-clearCache() in-flight purchase must neither resurrect the Keychain cache nor diverge controller state.
        controller.reset()
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil)
        let token = try #require(controller.beginPurchasing())
        #expect(resilient.clearCache() == true)
        #expect(controller.isActivePurchase(token) == false)

        controller.request(reason: "post-clear")
        controller.applyPurchasedSnapshot(paid, dismissIfUnlocked: true)
        #expect(controller.snapshot == .free)
        #expect(controller.isPresented == true)
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil)
        #expect(controller.endPurchasing(token) == true)
    }

    @Test("clearError clears failed refresh and restore errors and is a no-op when error is already nil")
    func clearErrorSemantics() async {
        let refreshCalls = Mutex(0)
        let restoreCalls = Mutex(0)
        let service = CallbackPaywallService(
            onCustomerInfo: {
                refreshCalls.withLock { $0 += 1 }
                throw PaywallTestFailureError(message: "refresh failed")
            },
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                throw PaywallTestFailureError(message: "restore failed")
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        func errorMutationCount(during action: () -> Void) -> Int {
            let changes = Mutex(0)
            withObservationTracking {
                _ = controller.error
            } onChange: {
                changes.withLock { $0 += 1 }
            }
            action()
            return changes.withLock { $0 }
        }

        // Calling clearError() when error is already nil is safe and does not emit an observation mutation.
        #expect(errorMutationCount { controller.clearError() } == 0)
        #expect(controller.error == nil)

        // Clears a failed refresh() error without calling the service again.
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(errorMutationCount { controller.clearError() } == 1)
        #expect(controller.error == nil)
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(restoreCalls.withLock { $0 } == 0)

        // Clears a failed restore() error, and a subsequent clearError() is a no-op.
        await controller.restore()
        #expect(controller.error == "restore failed")
        #expect(restoreCalls.withLock { $0 } == 1)
        #expect(errorMutationCount { controller.clearError() } == 1)
        #expect(controller.error == nil)

        #expect(errorMutationCount { controller.clearError() } == 0)
        #expect(controller.error == nil)
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(restoreCalls.withLock { $0 } == 1)
    }

    @Test("beginPurchasing clears error on success and preserves error when rejected by busy state")
    func beginPurchasingClearsAndPreservesError() async throws {
        let restoreGate = AsyncGate()
        let service = CallbackPaywallService(
            onCustomerInfo: { throw PaywallTestFailureError(message: "refresh failed") },
            onRestore: {
                await restoreGate.wait()
                throw PaywallTestFailureError(message: "restore failed")
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        // 1. Successful beginPurchasing() clears a failed refresh error synchronously.
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        let token1 = try #require(controller.beginPurchasing())
        #expect(controller.error == nil)

        // 2. Rejected by active purchase preserves a newly surfaced refresh error.
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(controller.beginPurchasing() == nil)
        #expect(controller.error == "refresh failed")
        #expect(controller.endPurchasing(token1) == true)

        // 3. Rejected by active offer-code redemption preserves controller.error.
        let redeemToken = controller.beginRedeemingCode()
        #expect(controller.beginPurchasing() == nil)
        #expect(controller.error == "refresh failed")
        controller.endRedeemingCode(redeemToken)

        // 4. Rejected by active restore preserves controller.error.
        let restoreTask = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(controller.beginPurchasing() == nil)
        #expect(controller.error == "refresh failed")

        // 5. After restore fails, successful beginPurchasing() clears the restore error synchronously.
        await restoreGate.release()
        await restoreTask.value
        #expect(controller.error == "restore failed")
        let token2 = try #require(controller.beginPurchasing())
        #expect(controller.error == nil)
        #expect(controller.endPurchasing(token2) == true)
    }
}

private struct PaywallTestFailureError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct CallbackStreamPaywallService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot
    let onRestore: @Sendable () async throws -> EntitlementSnapshot
    let makeStream: @Sendable () -> AsyncStream<EntitlementSnapshot>
    func customerInfo() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { makeStream() }
    func restorePurchases() async throws -> EntitlementSnapshot { try await onRestore() }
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
