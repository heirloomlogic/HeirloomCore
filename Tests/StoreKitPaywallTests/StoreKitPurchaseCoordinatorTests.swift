//
//  StoreKitPurchaseCoordinatorTests.swift
//  StoreKitPaywallTests
//
//  Tests for `StoreKitPurchaseCoordinator`, `StoreKitPurchaseNotice`, and
//  cross-flow busy coordination with `PaywallController`, `RedeemCodeButton`,
//  and `RedeemCodeSheetCoordinator`.
//

#if canImport(StoreKit)
import Foundation
import KeyValueStorage
import PaywallCore
import StoreKit
import Synchronization
import Testing

@testable import StoreKitPaywall

#if canImport(SwiftUI)
import SwiftUI
#endif

// MARK: - Fixtures

private let lifetimeProduct = StoreKitProduct(
    id: "com.example.app.lifetime",
    displayName: "Pro Lifetime",
    description: "One-time permanent unlock.",
    displayPrice: "$19.99",
    price: 19.99,
    kind: .lifetime,
    currencyCode: "USD"
)

private let monthlyProduct = StoreKitProduct(
    id: "com.example.app.monthly",
    displayName: "Pro Monthly",
    description: "Monthly subscription.",
    displayPrice: "$2.99",
    price: 2.99,
    kind: .subscription,
    currencyCode: "USD",
    subscriptionPeriod: StoreKitProduct.SubscriptionPeriod(unit: .month, value: 1)
)

private struct SampleFailureError: Error, LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

private actor CoordinatorTestGate {
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var parkedWaiters: [CheckedContinuation<Void, Never>] = []
    private var parkedCount = 0
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                parkedCount += 1
                parked.append(continuation)
                let waiters = parkedWaiters
                parkedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }
    }

    func waitUntilParked(count: Int = 1) async {
        while parkedCount < count && !released {
            await withCheckedContinuation { continuation in
                if parkedCount >= count || released {
                    continuation.resume()
                } else {
                    parkedWaiters.append(continuation)
                }
            }
        }
    }

    func release() {
        released = true
        let continuations = parked
        parked.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
        let waiters = parkedWaiters
        parkedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private struct CoordinatorStreamService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot
    let onRestore: @Sendable () async throws -> EntitlementSnapshot
    let makeStream: @Sendable () -> AsyncStream<EntitlementSnapshot>

    init(
        onCustomerInfo: @escaping @Sendable () async throws -> EntitlementSnapshot = { .free },
        onRestore: @escaping @Sendable () async throws -> EntitlementSnapshot = { .free },
        makeStream: @escaping @Sendable () -> AsyncStream<EntitlementSnapshot> = { AsyncStream { $0.finish() } }
    ) {
        self.onCustomerInfo = onCustomerInfo
        self.onRestore = onRestore
        self.makeStream = makeStream
    }

    func customerInfo() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { makeStream() }
    func restorePurchases() async throws -> EntitlementSnapshot { try await onRestore() }
}

// MARK: - Tests

@Suite("StoreKitPurchaseCoordinator")
@MainActor
struct StoreKitPurchaseCoordinatorTests {
    @Test("loadProducts caches loaded metadata, supports forceReload, and exposes primaryProduct and lookup")
    func loadProductsCachingAndForceReload() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let loadCount = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                let call = loadCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                return call == 1 ? [monthlyProduct] : [monthlyProduct, lifetimeProduct]
            },
            purchaseProduct: { _ in .userCancelled }
        )

        #expect(coordinator.products.isEmpty)
        #expect(coordinator.primaryProduct == nil)
        #expect(coordinator.hasAttemptedProductLoad == false)
        #expect(coordinator.isLoadingProducts == false)

        let first = await coordinator.loadProducts()
        #expect(first == [monthlyProduct])
        #expect(coordinator.primaryProduct == monthlyProduct)
        #expect(coordinator.product(id: monthlyProduct.id) == monthlyProduct)
        #expect(coordinator.product(id: lifetimeProduct.id) == nil)
        #expect(coordinator.hasAttemptedProductLoad == true)
        #expect(coordinator.notice == nil)
        #expect(loadCount.withLock { $0 } == 1)

        // Repeat call without forceReload returns cached products without invoking loader.
        let cached = await coordinator.loadProducts()
        #expect(cached == [monthlyProduct])
        #expect(loadCount.withLock { $0 } == 1)

        // forceReload bypasses cache and updates products.
        let reloaded = await coordinator.loadProducts(forceReload: true)
        #expect(reloaded == [monthlyProduct, lifetimeProduct])
        #expect(coordinator.product(id: lifetimeProduct.id) == lifetimeProduct)
        #expect(loadCount.withLock { $0 } == 2)
    }

    @Test("loadProducts handles failure, empty catalog .productUnavailable, and idempotent retry")
    func productLoadFailureUnavailableAndRetry() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let attempt = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                let current = attempt.withLock { count -> Int in
                    count += 1
                    return count
                }
                switch current {
                case 1:
                    throw SampleFailureError(text: "Network offline")
                case 2:
                    return []
                default:
                    return [lifetimeProduct]
                }
            },
            purchaseProduct: { _ in .userCancelled }
        )

        // 1. Network error sets .failed(message).
        let first = await coordinator.loadProducts()
        #expect(first.isEmpty)
        #expect(coordinator.hasAttemptedProductLoad == true)
        #expect(coordinator.notice == .failed("Network offline"))
        #expect(coordinator.notice?.message == "Network offline")

        // 2. Retry returning empty catalog sets .productUnavailable.
        let second = await coordinator.loadProducts()
        #expect(second.isEmpty)
        #expect(coordinator.notice == .productUnavailable)
        #expect(coordinator.notice?.message == "This product is currently unavailable.")

        // 3. Retry succeeding populates products and clears notice.
        let third = await coordinator.loadProducts()
        #expect(third == [lifetimeProduct])
        #expect(coordinator.notice == nil)
        #expect(attempt.withLock { $0 } == 3)
    }

    @Test("loadProduct(id:) supports dedicated loader, fallback catalog search, unavailable errors, and retry")
    func singleProductLoadAndRetry() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let attempts = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [] },
            loadProduct: { productID in
                let call = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    throw StoreKitPaywallError.productNotFound(productID)
                }
                return lifetimeProduct
            },
            purchaseProduct: { _ in .userCancelled }
        )

        let missing = await coordinator.loadProduct(id: lifetimeProduct.id)
        #expect(missing == nil)
        #expect(coordinator.notice == .productUnavailable)

        let loaded = await coordinator.loadProduct(id: lifetimeProduct.id)
        #expect(loaded == lifetimeProduct)
        #expect(coordinator.notice == nil)
        #expect(coordinator.product(id: lifetimeProduct.id) == lifetimeProduct)

        // Cached hit skips loader.
        let cached = await coordinator.loadProduct(id: lifetimeProduct.id)
        #expect(cached == lifetimeProduct)
        #expect(attempts.withLock { $0 } == 2)

        // Fallback path when loadProduct closure is nil.
        let fallbackCoordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [monthlyProduct] },
            purchaseProduct: { _ in .userCancelled }
        )
        let notInCatalog = await fallbackCoordinator.loadProduct(id: lifetimeProduct.id)
        #expect(notInCatalog == nil)
        #expect(fallbackCoordinator.notice == .productUnavailable)
        let inCatalog = await fallbackCoordinator.loadProduct(id: monthlyProduct.id)
        #expect(inCatalog == monthlyProduct)
    }

    @Test("concurrent loadProducts calls coalesce and task cancellation does not pollute notice")
    func coalescingAndCancellationOnProductLoad() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let gate = CoordinatorTestGate()
        let loadCalls = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                loadCalls.withLock { $0 += 1 }
                await gate.wait()
                try Task.checkCancellation()
                return [lifetimeProduct]
            },
            purchaseProduct: { _ in .userCancelled }
        )

        let taskA = Task { await coordinator.loadProducts() }
        await gate.waitUntilParked()
        #expect(coordinator.isLoadingProducts == true)
        #expect(coordinator.isBusy == true)

        let taskB = Task { await coordinator.loadProducts() }
        await Task.yield()
        #expect(loadCalls.withLock { $0 } == 1)

        await gate.release()
        let (resultA, resultB) = await (taskA.value, taskB.value)
        #expect(resultA == [lifetimeProduct])
        #expect(resultB == [lifetimeProduct])
        #expect(coordinator.isLoadingProducts == false)
        #expect(coordinator.isBusy == false)
        #expect(loadCalls.withLock { $0 } == 1)

        // Cancellation of a sole load clears isLoadingProducts without setting notice.
        let cancelGate = CoordinatorTestGate()
        let cancellingCoordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                await cancelGate.wait()
                try Task.checkCancellation()
                return [lifetimeProduct]
            },
            purchaseProduct: { _ in .userCancelled }
        )
        let cancelledTask = Task { await cancellingCoordinator.loadProducts() }
        await cancelGate.waitUntilParked()
        #expect(cancellingCoordinator.isLoadingProducts == true)
        cancelledTask.cancel()
        await cancelGate.release()
        _ = await cancelledTask.value
        #expect(cancellingCoordinator.isLoadingProducts == false)
        #expect(cancellingCoordinator.notice == nil)
    }

    #if !os(visionOS)
    @Test("single-flight guard prevents overlapping purchases and coordinates busy state across restore and redeem")
    func singleFlightAndCrossFlowBusyExclusion() async {
        let purchaseGate = CoordinatorTestGate()
        let restoreGate = CoordinatorTestGate()
        let purchaseCalls = Mutex(0)
        let restoreCalls = Mutex(0)
        let service = CoordinatorStreamService(
            onRestore: {
                restoreCalls.withLock { $0 += 1 }
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in true })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in
                purchaseCalls.withLock { $0 += 1 }
                await purchaseGate.wait()
                return .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true))
            }
        )

        let firstPurchase = Task { await coordinator.purchase(lifetimeProduct) }
        await purchaseGate.waitUntilParked()
        #expect(coordinator.isPurchasing == true)
        #expect(coordinator.purchasingProductID == lifetimeProduct.id)
        #expect(controller.isPurchasing == true)
        #expect(controller.isBusy == true)
        #if canImport(SwiftUI)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == true)
        var sheetPresented = true
        let sheetBinding = Binding(get: { sheetPresented }, set: { sheetPresented = $0 })
        let blockedNative = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: sheetBinding,
            code: nil,
            isBlocked: controller.isPurchasing
        )
        #expect(blockedNative.wrappedValue == false)
        var blockedOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.scheduleBlockedPresentationCancellation(
            isPresented: sheetBinding,
            onCompletion: { blockedOutcome = $0 }
        )
        for _ in 0..<50 where blockedOutcome == nil {
            await Task.yield()
        }
        #expect(sheetPresented == false)
        guard case .cancelled = blockedOutcome else {
            Issue.record("Expected .cancelled outcome when native sheet blocked by purchase")
            return
        }

        sheetPresented = true
        var externalBlockedOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
            isPresented: sheetBinding,
            controller: controller,
            appID: "123",
            code: "PROMO",
            systemOpenURL: { _, completion in
                Issue.record("External URL handoff must not run during purchase")
                completion(true)
            },
            onCompletion: { externalBlockedOutcome = $0 }
        )
        for _ in 0..<50 where externalBlockedOutcome == nil {
            await Task.yield()
        }
        #expect(sheetPresented == false)
        guard case .cancelled = externalBlockedOutcome else {
            Issue.record("Expected .cancelled outcome when external handoff blocked by purchase")
            return
        }
        #endif

        // Concurrent second purchase, restore, and openRedeemCode are all rejected while first purchase runs.
        let overlappingPurchase = await coordinator.purchase(monthlyProduct)
        #expect(overlappingPurchase == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)

        await controller.restore()
        #expect(restoreCalls.withLock { $0 } == 0)

        let openedRedeem = await controller.openRedeemCode(appID: "123", code: "PROMO")
        #expect(openedRedeem == false)

        await purchaseGate.release()
        let firstOutcome = await firstPurchase.value
        #expect(firstOutcome == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        #expect(coordinator.isPurchasing == false)
        #expect(coordinator.purchasingProductID == nil)
        #expect(controller.isPurchasing == false)
        #if canImport(SwiftUI)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == false)
        #endif

        // Active offer-code redemption blocks purchases.
        let redeemToken = controller.beginRedeemingCode()
        let blockedByRedeem = await coordinator.purchase(lifetimeProduct)
        #expect(blockedByRedeem == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)
        controller.endRedeemingCode(redeemToken)

        // Active restore blocks purchases until restore finishes.
        let restoreTask = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        let blockedByRestore = await coordinator.purchase(lifetimeProduct)
        #expect(blockedByRestore == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)
        await restoreGate.release()
        await restoreTask.value
    }

    @Test("purchase handles .purchased (with and without auto-dismiss), .pending, .userCancelled, and .failed")
    func purchaseOutcomesAndUnlockClearing() async throws {
        let streamContinuation = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let service = CoordinatorStreamService(
            makeStream: {
                AsyncStream { continuation in
                    streamContinuation.withLock { $0 = continuation }
                }
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        controller.startObserving()
        for _ in 0..<50 where streamContinuation.withLock({ $0 }) == nil {
            await Task.yield()
        }

        let nextBehavior = Mutex<@Sendable () throws -> StoreKitPurchaseResult>({ .userCancelled })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            dismissPaywallOnUnlock: true,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in try nextBehavior.withLock { $0 }() }
        )

        // 1. .userCancelled is ignored silently without polluting notice.
        controller.request(reason: "feature")
        nextBehavior.withLock { $0 = { .userCancelled } }
        let cancelOutcome = await coordinator.purchase(lifetimeProduct)
        #expect(cancelOutcome == .userCancelled)
        #expect(coordinator.notice == nil)
        #expect(controller.isPresented == true)

        // 2. Thrown StoreKitError.userCancelled is also ignored silently.
        nextBehavior.withLock { $0 = { throw StoreKitError.userCancelled } }
        let thrownCancelOutcome = await coordinator.purchase(lifetimeProduct)
        #expect(thrownCancelOutcome == .userCancelled)
        #expect(coordinator.notice == nil)

        // 3. Generic failure sets .failed(message) and can be cleared via clearNotice().
        nextBehavior.withLock { $0 = { throw SampleFailureError(text: "Payment declined") } }
        let failedOutcome = await coordinator.purchase(lifetimeProduct)
        #expect(failedOutcome == nil)
        #expect(coordinator.notice == .failed("Payment declined"))
        coordinator.clearNotice()
        #expect(coordinator.notice == nil)

        // 4. StoreKitPaywallError.productNotFound maps to .productUnavailable.
        nextBehavior.withLock { $0 = { throw StoreKitPaywallError.productNotFound(lifetimeProduct.id) } }
        let unavailableOutcome = await coordinator.purchase(lifetimeProduct)
        #expect(unavailableOutcome == nil)
        #expect(coordinator.notice == .productUnavailable)

        // 5. .pending sets .pendingApproval and clears automatically when live stream unlocks paid access.
        nextBehavior.withLock { $0 = { .pending } }
        let pendingOutcome = await coordinator.purchase(lifetimeProduct)
        #expect(pendingOutcome == .pending)
        #expect(coordinator.notice == .pendingApproval)
        #expect(coordinator.notice?.message == "Your purchase is pending approval.")
        #expect(controller.isPresented == true)

        let continuation = try #require(streamContinuation.withLock { $0 })
        continuation.yield(EntitlementSnapshot(isPro: true, hasPermanentLicense: true, source: .live))
        for _ in 0..<50 where !controller.isPaid {
            await Task.yield()
        }
        #expect(controller.isPaid == true)
        #expect(coordinator.notice == nil)
        #expect(controller.isPresented == false)

        // 6. .purchased with dismissPaywallOnUnlock == false updates snapshot without dismissing paywall.
        controller.reset()
        controller.request(reason: "upgrade")
        coordinator.dismissPaywallOnUnlock = false
        let introTrialSub = EntitlementSnapshot(
            isPro: true,
            hasPermanentLicense: false,
            trial: .active(
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                expiresAt: Date(timeIntervalSince1970: 1_700_604_800)
            )
        )
        nextBehavior.withLock { $0 = { .purchased(introTrialSub) } }
        let noDismissOutcome = await coordinator.purchase(monthlyProduct)
        #expect(noDismissOutcome == .purchased(introTrialSub))
        #expect(controller.snapshot == introTrialSub)
        #expect(controller.isPresented == true)
        #expect(coordinator.notice == nil)

        // 7. .purchased with dismissPaywallOnUnlock == true dismisses paywall even for intro-trial subscription.
        controller.reset()
        controller.request(reason: "upgrade")
        coordinator.dismissPaywallOnUnlock = true
        let dismissOutcome = await coordinator.purchase(monthlyProduct)
        #expect(dismissOutcome == .purchased(introTrialSub))
        #expect(controller.isPro == true)
        #expect(controller.isPresented == false)

        controller.stopObserving()
        continuation.finish()
    }

    @Test("controller.reset mid-purchase prevents stale purchase from clobbering state or a newer purchase")
    func resetMidPurchaseTokenSafety() async {
        let gate1 = CoordinatorTestGate()
        let gate2 = CoordinatorTestGate()
        let callIndex = Mutex(0)
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct, monthlyProduct] },
            purchaseProduct: { productID in
                let index = callIndex.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    await gate1.wait()
                    return .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true))
                }
                await gate2.wait()
                return productID == monthlyProduct.id ? .pending : .userCancelled
            }
        )

        let stalePurchase = Task { await coordinator.purchase(lifetimeProduct) }
        await gate1.waitUntilParked()
        #expect(coordinator.purchasingProductID == lifetimeProduct.id)

        controller.reset()
        #expect(controller.isPurchasing == false)

        let freshPurchase = Task { await coordinator.purchase(monthlyProduct) }
        await gate2.waitUntilParked()
        #expect(controller.isPurchasing == true)
        #expect(coordinator.purchasingProductID == monthlyProduct.id)

        // Stale purchase finishing must not apply snapshot, clear notice, or clear freshPurchase busy state.
        await gate1.release()
        let staleResult = await stalePurchase.value
        #expect(staleResult == nil)
        #expect(controller.snapshot == .free)
        #expect(controller.isPurchasing == true)
        #expect(coordinator.purchasingProductID == monthlyProduct.id)

        await gate2.release()
        let freshResult = await freshPurchase.value
        #expect(freshResult == .pending)
        #expect(coordinator.notice == .pendingApproval)
        #expect(controller.isPurchasing == false)
        #expect(coordinator.purchasingProductID == nil)
    }

    @Test("integrates cleanly with StoreKitPaywallService.mock")
    func integratesWithMockStoreKitPaywallService() async {
        let config = StoreKitPaywallConfiguration.lifetime(productID: lifetimeProduct.id)
        let service = StoreKitPaywallService.mock(
            configuration: config,
            products: [lifetimeProduct],
            isPro: true,
            hasPermanentLicense: true
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(service: service, controller: controller)

        let loaded = await coordinator.loadProducts()
        #expect(loaded == [lifetimeProduct])
        #expect(coordinator.primaryProduct == lifetimeProduct)

        controller.request(reason: "unlock")
        let outcome = await coordinator.purchase(lifetimeProduct)
        #expect(outcome == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        #expect(controller.isPaid == true)
        #expect(controller.isPresented == false)
        #expect(coordinator.notice == nil)
    }

    @Test("loadProduct(id:) does not poison full-catalog cache for subsequent loadProducts()")
    func singleProductLoadDoesNotPoisonCatalogCache() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let catalogLoads = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                catalogLoads.withLock { $0 += 1 }
                return [monthlyProduct, lifetimeProduct]
            },
            loadProduct: { _ in lifetimeProduct },
            purchaseProduct: { _ in .userCancelled }
        )

        let single = await coordinator.loadProduct(id: lifetimeProduct.id)
        #expect(single == lifetimeProduct)
        #expect(coordinator.products == [lifetimeProduct])
        #expect(catalogLoads.withLock { $0 } == 0)

        let catalog = await coordinator.loadProducts()
        #expect(catalogLoads.withLock { $0 } == 1)
        #expect(catalog == [monthlyProduct, lifetimeProduct])
        #expect(coordinator.products == [monthlyProduct, lifetimeProduct])

        // Subsequent non-forced call now uses the full-catalog cache.
        let cached = await coordinator.loadProducts()
        #expect(catalogLoads.withLock { $0 } == 1)
        #expect(cached == [monthlyProduct, lifetimeProduct])
    }

    @Test("controller.reset clears purchasingProductID immediately while purchase is still suspended")
    func resetClearsPurchasingProductIDImmediately() async {
        let gate = CoordinatorTestGate()
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in
                await gate.wait()
                return .userCancelled
            }
        )

        let purchaseTask = Task { await coordinator.purchase(lifetimeProduct) }
        await gate.waitUntilParked()
        #expect(coordinator.isPurchasing == true)
        #expect(coordinator.purchasingProductID == lifetimeProduct.id)

        controller.reset()
        #expect(controller.isPurchasing == false)
        #expect(coordinator.isPurchasing == false)
        #expect(coordinator.purchasingProductID == nil)

        await gate.release()
        _ = await purchaseTask.value
        #expect(coordinator.purchasingProductID == nil)
    }

    @Test(
        "Product.PurchaseError.productUnavailable maps to .productUnavailable and superseded fallback sets no notice"
    )
    func storeKitProductUnavailableAndFallbackSupersession() async {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let gate1 = CoordinatorTestGate()
        let callCount = Mutex(0)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: {
                let call = callCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    await gate1.wait()
                    return []
                }
                return [lifetimeProduct]
            },
            purchaseProduct: { _ in
                throw Product.PurchaseError.productUnavailable
            }
        )

        // 1. Native StoreKit Product.PurchaseError.productUnavailable classifies as .productUnavailable.
        let outcome = await coordinator.purchase(lifetimeProduct)
        #expect(outcome == nil)
        #expect(coordinator.notice == .productUnavailable)
        coordinator.clearNotice()

        // 2. Superseded fallback loadProduct(id:) when forceReload races must not leave stale .productUnavailable.
        let fallbackTask = Task { await coordinator.loadProduct(id: monthlyProduct.id) }
        await gate1.waitUntilParked()
        let freshCatalog = await coordinator.loadProducts(forceReload: true)
        #expect(freshCatalog == [lifetimeProduct])
        #expect(coordinator.notice == nil)

        await gate1.release()
        _ = await fallbackTask.value
        // Stale superseded call must not overwrite notice after fresh catalog loaded.
        #expect(coordinator.notice == nil)
    }

    #if canImport(SwiftUI)
    @Test("nativeSheetBinding allows dismissal writes while blocked and purchasing transition cancels presentation")
    func nativeSheetBindingPropagatesDismissalWhenBlocked() async {
        var presented = true
        let binding = Binding(get: { presented }, set: { presented = $0 })
        let native = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: binding,
            code: nil,
            isBlocked: true
        )
        #expect(native.wrappedValue == false)
        // Dismissal write (false) must propagate so isPresented does not stay stuck true post-purchase.
        native.wrappedValue = false
        #expect(presented == false)
        // Presentation write (true) remains blocked.
        native.wrappedValue = true
        #expect(presented == false)

        // When isPurchasing transitions to true while isPresented is true, presentation cancels cleanly.
        presented = true
        var outcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.handleBlockingStateChange(
            isBlocked: false,
            isPresented: binding,
            onCompletion: { outcome = $0 }
        )
        #expect(presented == true)
        #expect(outcome == nil)

        RedeemCodeSheetCoordinator.handleBlockingStateChange(
            isBlocked: true,
            isPresented: binding,
            onCompletion: { outcome = $0 }
        )
        for _ in 0..<50 where outcome == nil {
            await Task.yield()
        }
        #expect(presented == false)
        guard case .cancelled = outcome else {
            Issue.record("Expected .cancelled outcome when purchase starts while isPresented is true")
            return
        }
    }

    @Test("active restore blocks RedeemCodeSheetCoordinator even after live stream clears isLoading")
    func restoreBlocksRedeemCodeSheetCoordinator() async throws {
        let restoreGate = CoordinatorTestGate()
        let streamHolder = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let service = CoordinatorStreamService(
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
        let controller = PaywallController(service: service, openURL: { _ in true })
        controller.startObserving()
        for _ in 0..<50 where streamHolder.withLock({ $0 }) == nil {
            await Task.yield()
        }

        let restoreTask = try #require(controller.startRestore())
        #expect(RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) == true)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == true)

        await restoreGate.waitUntilParked()
        let continuation = try #require(streamHolder.withLock { $0 })
        continuation.yield(EntitlementSnapshot(isPro: false, source: .live))
        for _ in 0..<50 where controller.isLoading {
            await Task.yield()
        }
        #expect(controller.isLoading == false)
        #expect(controller.isRestoring == true)
        #expect(RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) == true)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == true)

        var presented = true
        let binding = Binding(get: { presented }, set: { presented = $0 })
        let blockedNative = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: binding,
            code: nil,
            isBlocked: RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller)
        )
        #expect(blockedNative.wrappedValue == false)

        var handoffOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
            isPresented: binding,
            controller: controller,
            appID: "123",
            code: "PROMO",
            systemOpenURL: { _, completion in
                Issue.record("External URL handoff must not run while restore is active")
                completion(true)
            },
            onCompletion: { handoffOutcome = $0 }
        )
        for _ in 0..<50 where handoffOutcome == nil {
            await Task.yield()
        }
        #expect(presented == false)
        guard case .cancelled = handoffOutcome else {
            Issue.record("Expected .cancelled outcome when external handoff blocked by restore")
            return
        }

        presented = true
        var transitionOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.handleBlockingStateChange(
            isBlocked: RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller),
            isPresented: binding,
            onCompletion: { transitionOutcome = $0 }
        )
        for _ in 0..<50 where transitionOutcome == nil {
            await Task.yield()
        }
        #expect(presented == false)
        guard case .cancelled = transitionOutcome else {
            Issue.record("Expected .cancelled outcome when blocking state activates while isPresented is true")
            return
        }

        await restoreGate.release()
        await restoreTask.value
        #expect(RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) == false)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == false)
        controller.stopObserving()
        continuation.finish()
    }
    #endif

    @Test("startPurchase sets busy state synchronously, supports cancellation, reset, deinit, and mutual exclusion")
    func startPurchaseSynchronousSemantics() async throws {
        let purchaseGate = CoordinatorTestGate()
        let restoreGate = CoordinatorTestGate()
        let purchaseCalls = Mutex(0)
        let service = CoordinatorStreamService(
            onRestore: {
                await restoreGate.wait()
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        var coordinator: StoreKitPurchaseCoordinator? = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct, monthlyProduct] },
            purchaseProduct: { _ in
                purchaseCalls.withLock { $0 += 1 }
                await purchaseGate.wait()
                return .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true))
            }
        )
        let activeCoordinator = try #require(coordinator)

        // Seed a failure notice to confirm pre-cancelled startPurchase does not clear it.
        activeCoordinator.clearNotice()
        let failingCoordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { throw SampleFailureError(text: "Load failed") },
            purchaseProduct: { _ in .userCancelled }
        )
        _ = await failingCoordinator.loadProducts()
        #expect(failingCoordinator.notice == .failed("Load failed"))
        let preCancelledTask = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return failingCoordinator.startPurchase(lifetimeProduct)
        }.value
        #expect(preCancelledTask == nil)
        #expect(failingCoordinator.notice == .failed("Load failed"))
        #expect(controller.isPurchasing == false)

        // 1. Synchronous startPurchase closes single-turn window against duplicate purchase, restore, and redeem.
        let task1 = try #require(activeCoordinator.startPurchase(lifetimeProduct))
        #expect(activeCoordinator.isPurchasing == true)
        #expect(activeCoordinator.purchasingProductID == lifetimeProduct.id)
        #expect(activeCoordinator.isBusy == true)
        #expect(controller.isPurchasing == true)
        #expect(controller.isBusy == true)
        #expect(activeCoordinator.startPurchase(monthlyProduct) == nil)
        #expect(controller.startRestore() == nil)
        #if canImport(SwiftUI)
        #expect(RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) == true)
        #endif

        await purchaseGate.waitUntilParked()
        await purchaseGate.release()
        let result1 = await task1.value
        #expect(result1 == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        #expect(activeCoordinator.isPurchasing == false)
        #expect(activeCoordinator.purchasingProductID == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)

        // 2. Same-turn startRestore blocks immediate startPurchase.
        let restoreTask = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)
        #expect(activeCoordinator.startPurchase(lifetimeProduct) == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)
        await restoreGate.waitUntilParked()
        await restoreGate.release()
        await restoreTask.value

        // 3. Cancelling launched task before it runs skips purchaseHandler and clears flags.
        let cancelledTask = try #require(activeCoordinator.startPurchase(monthlyProduct))
        #expect(activeCoordinator.isPurchasing == true)
        #expect(activeCoordinator.purchasingProductID == monthlyProduct.id)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == nil)
        #expect(activeCoordinator.isPurchasing == false)
        #expect(activeCoordinator.purchasingProductID == nil)
        #expect(controller.isPurchasing == false)
        #expect(purchaseCalls.withLock { $0 } == 1)

        // 4. controller.reset() before launched task runs prevents stale purchase from touching fresh purchase.
        let resetGate = CoordinatorTestGate()
        let resetCalls = Mutex(0)
        let resetCoordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct, monthlyProduct] },
            purchaseProduct: { productID in
                resetCalls.withLock { $0 += 1 }
                await resetGate.wait()
                return productID == monthlyProduct.id ? .pending : .userCancelled
            }
        )
        let staleStart = try #require(resetCoordinator.startPurchase(lifetimeProduct))
        controller.reset()
        let freshStart = try #require(resetCoordinator.startPurchase(monthlyProduct))
        #expect(resetCoordinator.purchasingProductID == monthlyProduct.id)
        await resetGate.release()
        #expect(await staleStart.value == nil)
        #expect(await freshStart.value == .pending)
        #expect(resetCalls.withLock { $0 } == 1)
        #expect(resetCoordinator.isPurchasing == false)
        #expect(resetCoordinator.purchasingProductID == nil)

        // 5. Deallocating coordinator before launched task runs still releases controller.isPurchasing.
        controller.reset()
        var ephemeral: StoreKitPurchaseCoordinator? = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [] },
            purchaseProduct: { _ in .userCancelled }
        )
        let ephemeralTask = try #require(ephemeral?.startPurchase(lifetimeProduct.id))
        #expect(controller.isPurchasing == true)
        ephemeral = nil
        coordinator = nil
        #expect(await ephemeralTask.value == nil)
        #expect(controller.isPurchasing == false)
    }

    #if canImport(UIKit) && !os(watchOS)
    @Test("startPurchase(_:confirmIn:) overloads type-check for product ID and StoreKitProduct")
    func startPurchaseConfirmInOverloadsTypeCheck() {
        let byID: (StoreKitPurchaseCoordinator) -> (String, UIScene) -> Task<StoreKitPurchaseResult?, Never>? = {
            coordinator in { coordinator.startPurchase($0, confirmIn: $1) }
        }
        let byProduct:
            (StoreKitPurchaseCoordinator) -> (StoreKitProduct, UIScene) -> Task<StoreKitPurchaseResult?, Never>? = {
                coordinator in { coordinator.startPurchase($0, confirmIn: $1) }
            }
        _ = (byID, byProduct)
    }
    #endif

    @Test("stream upgrade from native intro trial to paid dismisses paywall without dismissing paid refreshes")
    func introTrialToPaidDismissesPaywall() async throws {
        let streamContinuation = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let service = CoordinatorStreamService(
            makeStream: {
                AsyncStream { continuation in
                    streamContinuation.withLock { $0 = continuation }
                }
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            dismissPaywallOnUnlock: true,
            loadProducts: { [monthlyProduct, lifetimeProduct] },
            purchaseProduct: { _ in .userCancelled }
        )
        controller.startObserving()
        for _ in 0..<50 where streamContinuation.withLock({ $0 }) == nil {
            await Task.yield()
        }
        let continuation = try #require(streamContinuation.withLock { $0 })

        // User starts on a native StoreKit intro trial (isPro: true, isPaid: false).
        let introTrial = EntitlementSnapshot(
            isPro: true,
            hasPermanentLicense: false,
            trial: .active(
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                expiresAt: Date(timeIntervalSince1970: 1_700_604_800)
            ),
            source: .live
        )
        continuation.yield(introTrial)
        for _ in 0..<50 where !controller.isPro {
            await Task.yield()
        }
        controller.request(reason: "lifetime-upgrade")
        #expect(controller.isPresented == true)

        // Upgrading to a paid lifetime license dismisses the paywall.
        let paidLifetime = EntitlementSnapshot(isPro: false, hasPermanentLicense: true, source: .live)
        continuation.yield(paidLifetime)
        for _ in 0..<50 where !controller.isPaid {
            await Task.yield()
        }
        #expect(controller.isPaid == true)
        #expect(controller.isPresented == false)

        // Paid -> paid refresh does not dismiss a newly opened paywall.
        controller.request(reason: "manage")
        continuation.yield(EntitlementSnapshot(isPro: true, hasPermanentLicense: true, source: .live))
        for _ in 0..<50 where !controller.isPro {
            await Task.yield()
        }
        #expect(controller.isPresented == true)
        #expect(coordinator.isPurchasing == false)

        controller.stopObserving()
        continuation.finish()
    }

    @Test(
        "purchase without startObserving persists into ResilientPaywallService cache and hydrates offline cold launch"
    )
    func purchaseWithoutObservingPersistsIntoResilientCache() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        let config = StoreKitPaywallConfiguration.lifetime(productID: lifetimeProduct.id)
        let backend = PurchaseRecordingBackend(
            productID: lifetimeProduct.id,
            purchaseDate: now
        )
        let storeKit = StoreKitPaywallService(
            configuration: config,
            backend: backend,
            now: { now }
        )
        let resilient = ResilientPaywallService(
            base: storeKit,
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
        let coordinator = StoreKitPurchaseCoordinator(service: storeKit, controller: controller)

        // Intentionally never call controller.startObserving() (onboarding paywall before root .task).
        #expect(controller.isPaid == false)
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil)

        let outcome = await coordinator.purchase(lifetimeProduct)
        let expected = EntitlementSnapshot(isPro: false, hasPermanentLicense: true)
        #expect(outcome == .purchased(expected))
        #expect(controller.hasPermanentLicense == true)
        #expect(controller.isPaid == true)

        // Immediate offline cold launch hydrates the purchased entitlement synchronously from cache.
        let offlineResilient = ResilientPaywallService(
            base: FailingCoordinatorPaywallService(),
            store: store,
            maxAttempts: 1,
            now: { now }
        )
        let coldController = PaywallController(
            service: offlineResilient,
            hydratedFrom: store,
            now: now,
            openURL: { _ in }
        )
        #expect(coldController.hasPermanentLicense == true)
        #expect(coldController.isPaid == true)
        let cachedRead = try await offlineResilient.customerInfo()
        #expect(cachedRead.hasPermanentLicense == true)
        #expect(cachedRead.source == .cache)

        // startPurchase(_:) also persists synchronously before its returned task settles.
        let startStore = InMemoryKeyValueStore()
        let mockStoreKit = StoreKitPaywallService.mock(
            configuration: config,
            products: [lifetimeProduct],
            isPro: true,
            hasPermanentLicense: true
        )
        let startResilient = ResilientPaywallService(
            base: mockStoreKit,
            store: startStore,
            maxAttempts: 1,
            now: { now }
        )
        let startController = PaywallController(
            service: startResilient,
            hydratedFrom: startStore,
            now: now,
            openURL: { _ in }
        )
        let startCoordinator = StoreKitPurchaseCoordinator(
            service: mockStoreKit,
            controller: startController
        )
        let startedTask = try #require(startCoordinator.startPurchase(lifetimeProduct))
        let startOutcome = await startedTask.value
        #expect(startOutcome == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
        let hydratedStart = ResilientPaywallService.cachedSnapshot(from: startStore, now: now)
        #expect(hydratedStart?.hasPermanentLicense == true)
        #expect(hydratedStart?.isPro == true)
    }

    @Test(
        "purchase persists synchronously while startObserving is active even when stream only delivered earlier free"
    )
    func purchasePersistsSynchronouslyBeforeStreamHopAndOverwritesMidPurchaseFreeStream() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        let purchaseGate = CoordinatorTestGate()
        let streamHolder = Mutex<AsyncStream<EntitlementSnapshot>.Continuation?>(nil)
        let base = CoordinatorStreamService(
            onCustomerInfo: { throw SampleFailureError(text: "offline") },
            makeStream: {
                AsyncStream { continuation in
                    streamHolder.withLock { $0 = continuation }
                }
            }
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
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in
                await purchaseGate.wait()
                return .purchased(paid)
            }
        )

        controller.startObserving()
        let streamDeadline = ContinuousClock.now + .seconds(5)
        while streamHolder.withLock({ $0 }) == nil {
            try #require(ContinuousClock.now < streamDeadline, "Timed out waiting for stream attachment")
            try await Task.sleep(for: .milliseconds(2))
        }
        let continuation = try #require(streamHolder.withLock { $0 })

        let purchaseTask = Task { await coordinator.purchase(lifetimeProduct) }
        await purchaseGate.waitUntilParked()

        // An initial live .free snapshot arrives on the stream while the purchase sheet is open.
        continuation.yield(EntitlementSnapshot(isPro: false, hasPermanentLicense: false, source: .live))
        let cacheDeadline = ContinuousClock.now + .seconds(5)
        while ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil {
            try #require(ContinuousClock.now < cacheDeadline, "Timed out waiting for stream cache write")
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now)?.isPaid == false)

        // Purchase finishes; we intentionally do not yield paid on the stream (simulating termination before stream hop).
        await purchaseGate.release()
        let outcome = await purchaseTask.value
        #expect(outcome == .purchased(paid))
        #expect(controller.hasPermanentLicense == true)

        // Cache is already updated synchronously on return from purchase().
        let coldController = PaywallController(
            service: ResilientPaywallService(
                base: FailingCoordinatorPaywallService(),
                store: store,
                maxAttempts: 1,
                now: { now }
            ),
            hydratedFrom: store,
            now: now,
            openURL: { _ in }
        )
        #expect(coldController.hasPermanentLicense == true)
        #expect(coldController.isPro == true)

        controller.stopObserving()
        continuation.finish()
    }

    @Test("clearCache mid-purchase prevents pre-clear entitlement resurrection while post-clear purchase persists")
    func clearCacheMidPurchasePreventsResurrectionAndAllowsPostClearPurchase() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        let gate1 = CoordinatorTestGate()
        let purchaseCalls = Mutex(0)
        let resilient = ResilientPaywallService(
            base: FailingCoordinatorPaywallService(),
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
        let preClearPaid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        let postClearSub = EntitlementSnapshot(isPro: true, hasPermanentLicense: false)
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct, monthlyProduct] },
            purchaseProduct: { _ in
                let call = purchaseCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    await gate1.wait()
                    return .purchased(preClearPaid)
                }
                return .purchased(postClearSub)
            }
        )

        // 1. Direct resilient.clearCache() mid-purchase blocks resurrection into Keychain and keeps memory aligned.
        controller.request(reason: "upgrade")
        let stalePurchase = Task { await coordinator.purchase(lifetimeProduct) }
        await gate1.waitUntilParked()
        #expect(resilient.clearCache() == true)

        await gate1.release()
        let staleOutcome = await stalePurchase.value
        #expect(staleOutcome == nil)
        #expect(controller.snapshot == .free)
        #expect(controller.isPresented == true)
        #expect(controller.isPurchasing == false)
        #expect(coordinator.purchasingProductID == nil)
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil)

        // 2. A fresh post-clear purchase (while streamFenced was true) persists and updates memory cleanly.
        let freshOutcome = await coordinator.purchase(monthlyProduct)
        #expect(freshOutcome == .purchased(postClearSub))
        #expect(controller.isPro == true)
        #expect(controller.hasPermanentLicense == false)
        #expect(controller.isPresented == false)
        let cachedAfterFresh = ResilientPaywallService.cachedSnapshot(from: store, now: now)
        #expect(cachedAfterFresh?.isPro == true)
        #expect(cachedAfterFresh?.hasPermanentLicense == false)

        // 3. startPurchase followed by direct clearCache before execution skips invoking purchaseProduct.
        let beforeSkippedCount = purchaseCalls.withLock { $0 }
        let skippedTask = try #require(coordinator.startPurchase(monthlyProduct))
        #expect(resilient.clearCache() == true)
        let skippedOutcome = await skippedTask.value
        #expect(skippedOutcome == nil)
        #expect(purchaseCalls.withLock { $0 } == beforeSkippedCount)
        #expect(ResilientPaywallService.cachedSnapshot(from: store, now: now) == nil)
        #expect(controller.isPurchasing == false)
    }

    @Test("purchase completed just as caller task cancels still persists into ResilientPaywallService cache")
    func purchaseCompletedAsCallerCancelsStillPersists() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = InMemoryKeyValueStore()
        let gate = CoordinatorTestGate()
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        let resilient = ResilientPaywallService(
            base: FailingCoordinatorPaywallService(),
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
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in
                await gate.wait()
                return .purchased(paid)
            }
        )

        let task = Task { await coordinator.purchase(lifetimeProduct) }
        await gate.waitUntilParked()
        task.cancel()
        await gate.release()

        let outcome = await task.value
        #expect(outcome == .purchased(paid))
        #expect(controller.hasPermanentLicense == true)
        let cached = ResilientPaywallService.cachedSnapshot(from: store, now: now)
        #expect(cached?.hasPermanentLicense == true)
        #expect(cached?.isPro == true)
    }

    enum PurchaseErrorClearingOutcome: Sendable, CustomTestStringConvertible {
        case pending
        case userCancelled
        case failed
        case purchased

        var testDescription: String {
            switch self {
            case .pending: "pending"
            case .userCancelled: "userCancelled"
            case .failed: "failed"
            case .purchased: "purchased"
            }
        }
    }

    @Test(
        "purchase clears prior controller error synchronously on start and keeps it cleared across outcomes",
        arguments: [
            PurchaseErrorClearingOutcome.pending,
            .userCancelled,
            .failed,
            .purchased,
        ]
    )
    func purchaseClearsPriorControllerErrorAcrossOutcomes(
        outcomeKind: PurchaseErrorClearingOutcome
    ) async throws {
        let purchaseGate = CoordinatorTestGate()
        let service = CoordinatorStreamService(
            onCustomerInfo: { throw SampleFailureError(text: "refresh failed") },
            onRestore: { throw SampleFailureError(text: "restore failed") }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct] },
            purchaseProduct: { _ in
                await purchaseGate.wait()
                switch outcomeKind {
                case .pending:
                    return .pending
                case .userCancelled:
                    return .userCancelled
                case .failed:
                    throw SampleFailureError(text: "purchase failed")
                case .purchased:
                    return .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true))
                }
            }
        )

        await controller.restore()
        #expect(controller.error == "restore failed")

        let purchaseTask = Task { await coordinator.purchase(lifetimeProduct) }
        await purchaseGate.waitUntilParked()
        #expect(controller.isPurchasing == true)
        #expect(controller.error == nil)

        await purchaseGate.release()
        let result = await purchaseTask.value
        #expect(controller.error == nil)
        switch outcomeKind {
        case .pending:
            #expect(result == .pending)
            #expect(coordinator.notice == .pendingApproval)
        case .userCancelled:
            #expect(result == .userCancelled)
            #expect(coordinator.notice == nil)
        case .failed:
            #expect(result == nil)
            #expect(coordinator.notice == .failed("purchase failed"))
        case .purchased:
            #expect(result == .purchased(EntitlementSnapshot(isPro: true, hasPermanentLicense: true)))
            #expect(coordinator.notice == nil)
        }
    }

    @Test("startPurchase clears controller error synchronously before its task runs and rejected calls preserve error")
    func startPurchaseClearsErrorSynchronouslyAndRejectedPurchasesPreserveError() async throws {
        let purchaseGate = CoordinatorTestGate()
        let restoreGate = CoordinatorTestGate()
        let purchaseCalls = Mutex(0)
        let service = CoordinatorStreamService(
            onCustomerInfo: { throw SampleFailureError(text: "refresh failed") },
            onRestore: {
                await restoreGate.wait()
                throw SampleFailureError(text: "restore failed")
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })
        let coordinator = StoreKitPurchaseCoordinator(
            controller: controller,
            loadProducts: { [lifetimeProduct, monthlyProduct] },
            purchaseProduct: { _ in
                purchaseCalls.withLock { $0 += 1 }
                await purchaseGate.wait()
                return .pending
            }
        )

        // 1. Pre-cancelled purchase(_:) and startPurchase(_:) preserve controller.error.
        await controller.refresh()
        #expect(controller.error == "refresh failed")

        let preCancelledPurchase = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.purchase(lifetimeProduct)
        }.value
        #expect(preCancelledPurchase == nil)
        #expect(controller.error == "refresh failed")
        #expect(purchaseCalls.withLock { $0 } == 0)

        let preCancelledStart = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return coordinator.startPurchase(lifetimeProduct)
        }.value
        #expect(preCancelledStart == nil)
        #expect(controller.error == "refresh failed")
        #expect(purchaseCalls.withLock { $0 } == 0)

        // 2. Rejected by active offer-code redemption preserves controller.error.
        let redeemToken = controller.beginRedeemingCode()
        #expect(await coordinator.purchase(lifetimeProduct) == nil)
        #expect(coordinator.startPurchase(lifetimeProduct) == nil)
        #expect(controller.error == "refresh failed")
        #expect(purchaseCalls.withLock { $0 } == 0)
        controller.endRedeemingCode(redeemToken)

        // 3. Rejected by active restore preserves controller.error.
        let restoreTask = Task { await controller.restore() }
        await restoreGate.waitUntilParked()
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(await coordinator.purchase(lifetimeProduct) == nil)
        #expect(coordinator.startPurchase(lifetimeProduct) == nil)
        #expect(controller.error == "refresh failed")
        #expect(purchaseCalls.withLock { $0 } == 0)

        await restoreGate.release()
        await restoreTask.value
        #expect(controller.error == "restore failed")

        // 4. startPurchase(_:) clears controller.error synchronously before the returned task executes.
        let startedTask = try #require(coordinator.startPurchase(lifetimeProduct))
        #expect(controller.isPurchasing == true)
        #expect(controller.error == nil)
        #expect(purchaseCalls.withLock { $0 } == 0)

        // 5. Rejected by active purchase preserves a newly surfaced refresh error.
        await purchaseGate.waitUntilParked()
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(await coordinator.purchase(monthlyProduct) == nil)
        #expect(coordinator.startPurchase(monthlyProduct) == nil)
        #expect(controller.error == "refresh failed")
        #expect(purchaseCalls.withLock { $0 } == 1)

        await purchaseGate.release()
        #expect(await startedTask.value == .pending)
        #expect(controller.isPurchasing == false)
        #expect(controller.error == "refresh failed")

        // 6. Cancelling a started purchase before its task runs keeps the error cleared without calling purchaseProduct.
        let cancelledStart = try #require(coordinator.startPurchase(lifetimeProduct))
        #expect(controller.error == nil)
        cancelledStart.cancel()
        #expect(await cancelledStart.value == nil)
        #expect(controller.error == nil)
        #expect(purchaseCalls.withLock { $0 } == 1)

        // 7. A failed refresh error is also cleared by purchase(_:).
        await controller.refresh()
        #expect(controller.error == "refresh failed")
        #expect(await coordinator.purchase(lifetimeProduct) == .pending)
        #expect(controller.error == nil)
        #expect(purchaseCalls.withLock { $0 } == 2)
    }
    #endif
}

private struct FailingCoordinatorPaywallService: PaywallService {
    func customerInfo() async throws -> EntitlementSnapshot {
        throw SampleFailureError(text: "offline")
    }

    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        throw SampleFailureError(text: "offline")
    }
}

private actor PurchaseRecordingBackend: StoreKitBackend {
    private let productID: String
    private let purchaseDate: Date
    private var purchased: [StoreKitTransactionRecord] = []

    init(productID: String, purchaseDate: Date) {
        self.productID = productID
        self.purchaseDate = purchaseDate
    }

    func currentEntitlements() async -> [StoreKitTransactionRecord] { purchased }
    nonisolated func transactionUpdates() -> AsyncStream<StoreKitTransactionRecord> { AsyncStream { $0.finish() } }
    func appTransaction() async -> StoreKitAppTransactionInfo? { nil }
    func isInBillingGracePeriod(
        for productIDs: Set<String>,
        groupIDs: Set<String>,
        now: Date
    ) async throws -> Bool { false }
    func products(for ids: Set<String>) async throws -> [StoreKitProductMetadata] { [] }
    #if !os(visionOS)
    func purchase(productID: String) async throws -> StoreKitBackendPurchaseOutcome {
        let tx = StoreKitTransactionRecord(
            id: 42,
            productID: productID,
            productType: .nonConsumable,
            purchaseDate: purchaseDate
        )
        purchased = [tx]
        return .success(tx)
    }
    #endif
    #if canImport(UIKit) && !os(watchOS)
    func purchase(productID: String, confirmIn scene: UIScene) async throws -> StoreKitBackendPurchaseOutcome {
        let tx = StoreKitTransactionRecord(
            id: 42,
            productID: productID,
            productType: .nonConsumable,
            purchaseDate: purchaseDate
        )
        purchased = [tx]
        return .success(tx)
    }
    #endif
    func sync() async throws {}
}
#endif
