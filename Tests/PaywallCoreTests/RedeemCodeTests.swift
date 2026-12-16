//
//  RedeemCodeTests.swift
//  PaywallCoreTests
//
//  Tests cross-platform offer-code URL building, Bool/Void URL openers,
//  observable isRedeemingCode presentation state, guaranteed refresh callback
//  delivery, foreground entitlement refresh bookkeeping, and offer-code
//  presentation error/cancellation handling.
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import PaywallCore

#if os(macOS) && canImport(AppKit)
import AppKit
#endif

@Suite("RedeemCode")
@MainActor
struct RedeemCodeTests {
    @Test("RedeemCodeURL builds base and parameterized Apple redemption URLs")
    func redeemCodeURLVariants() {
        #expect(
            RedeemCodeURL.url() == URL(string: "https://apps.apple.com/redeem")
        )
        #expect(
            RedeemCodeURL.url(appID: "   ", code: "\n\t ")
                == URL(string: "https://apps.apple.com/redeem")
        )
        #expect(
            RedeemCodeURL.url(appID: "123456789")
                == URL(string: "https://apps.apple.com/redeem?ctx=offercodes&id=123456789")
        )
        #expect(
            RedeemCodeURL.url(appID: " 123456789 ", code: " SAVE50 ")
                == URL(string: "https://apps.apple.com/redeem?ctx=offercodes&id=123456789&code=SAVE50")
        )
        #expect(
            RedeemCodeURL.url(code: "A B&C")
                == URL(string: "https://apps.apple.com/redeem?code=A%20B%26C")
        )
    }

    @Test("RedeemCodeError provides descriptive LocalizedError messages")
    func errorDescriptions() throws {
        let unsupported = RedeemCodeError.unsupportedPlatform
        let url = try #require(URL(string: "https://apps.apple.com/redeem"))
        let openFailed = RedeemCodeError.unableToOpenRedemptionURL(url)

        #expect(unsupported.errorDescription?.contains("not supported") == true)
        #expect(openFailed.errorDescription?.contains("https://apps.apple.com/redeem") == true)
    }

    @Test("openRedeemCode opens URL, tracks pending state, and refreshes at most once")
    func openRedeemCodeAndManualForegroundRefresh() async throws {
        let openedURLs = Mutex<[URL]>([])
        let refreshCalls = Mutex(0)
        let service = CountingPaywallService(
            onCustomerInfo: {
                refreshCalls.withLock { $0 += 1 }
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(
            service: service,
            openURL: { url in openedURLs.withLock { $0.append(url) } }
        )

        let opened = await controller.openRedeemCode(appID: "987654321", code: "WELCOME")

        let expectedURL = try #require(
            URL(string: "https://apps.apple.com/redeem?ctx=offercodes&id=987654321&code=WELCOME")
        )
        #expect(opened == true)
        #expect(openedURLs.withLock { $0 } == [expectedURL])
        #expect(controller.isAwaitingExternalRedemption == true)
        #expect(controller.isRedeemingCode == false)
        #expect(refreshCalls.withLock { $0 } == 0)

        await controller.refreshIfAwaitingExternalRedemption()
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isPro == true)
        #expect(refreshCalls.withLock { $0 } == 1)

        // Second foreground return must not trigger another refresh.
        await controller.refreshIfAwaitingExternalRedemption()
        #expect(refreshCalls.withLock { $0 } == 1)
    }

    @Test("Bool-returning custom openURL failure does not arm isAwaitingExternalRedemption")
    func boolURLOpenerFailureDoesNotArmExternalRedemption() async throws {
        let openedURLs = Mutex<[URL]>([])
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(
            service: service,
            openURL: { url in
                openedURLs.withLock { $0.append(url) }
                return false
            }
        )

        let opened = await controller.openRedeemCode(appID: "123", code: "PROMO")

        #expect(opened == false)
        #expect(openedURLs.withLock { $0.count } == 1)
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isRedeemingCode == false)

        let store = InMemoryKeyValueStore()
        let hydrated = PaywallController(
            service: service,
            hydratedFrom: store,
            openURL: { _ in false }
        )
        let hydratedOpened = await hydrated.openRedeemCode(appID: "123")
        #expect(hydratedOpened == false)
        #expect(hydrated.isAwaitingExternalRedemption == false)
    }

    @Test("Bool-returning custom openURL success arms external redemption and sets isRedeemingCode in flight")
    func boolURLOpenerSuccessTracksRedeemingState() async {
        let gate = RedemptionAsyncGate()
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(
            service: service,
            openURL: { _ in
                await gate.wait()
                return true
            }
        )

        let openTask = Task {
            await controller.openRedeemCode(appID: "555", code: "GIFT")
        }
        await gate.waitUntilParked()
        #expect(controller.isRedeemingCode == true)
        #expect(controller.isAwaitingExternalRedemption == false)

        await gate.release()
        let opened = await openTask.value
        #expect(opened == true)
        #expect(controller.isRedeemingCode == false)
        #expect(controller.isAwaitingExternalRedemption == true)
    }

    @Test("openRedeemCode cancelled while URL opener is suspended does not arm external redemption")
    func cancelledOpenRedeemCodeDoesNotArmExternalRedemption() async {
        let gate = RedemptionAsyncGate()
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(
            service: service,
            openURL: { _ in
                await gate.wait()
                return true
            }
        )

        let openTask = Task {
            await controller.openRedeemCode(appID: "555", code: "GIFT")
        }
        await gate.waitUntilParked()
        openTask.cancel()
        await gate.release()

        let opened = await openTask.value
        #expect(opened == false)
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isRedeemingCode == false)
    }

    @Test("reset during suspended openRedeemCode does not re-arm isAwaitingExternalRedemption")
    func resetDuringOpenRedeemCodeDoesNotRearmExternalRedemption() async {
        let gate = RedemptionAsyncGate()
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(
            service: service,
            openURL: { _ in
                await gate.wait()
                return true
            }
        )

        let openTask = Task {
            await controller.openRedeemCode(appID: "555", code: "GIFT")
        }
        await gate.waitUntilParked()
        #expect(controller.isRedeemingCode == true)

        controller.reset()
        #expect(controller.isRedeemingCode == false)
        #expect(controller.isAwaitingExternalRedemption == false)

        await gate.release()
        let opened = await openTask.value
        #expect(opened == false)
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isRedeemingCode == false)
    }

    @Test("refreshIfAwaitingExternalRedemption sets isRedeemingCode while post-redemption refresh is in flight")
    func refreshIfAwaitingExternalRedemptionTracksRedeemingState() async {
        let gate = RedemptionAsyncGate()
        let service = CountingPaywallService(
            onCustomerInfo: {
                await gate.wait()
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in true })

        // No-op when not awaiting external redemption.
        await controller.refreshIfAwaitingExternalRedemption()
        #expect(controller.isRedeemingCode == false)

        await controller.openRedeemCode(appID: "555", code: "GIFT")
        #expect(controller.isAwaitingExternalRedemption == true)
        #expect(controller.isRedeemingCode == false)

        let refreshTask = Task {
            await controller.refreshIfAwaitingExternalRedemption()
        }
        await gate.waitUntilParked()
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isRedeemingCode == true)

        await gate.release()
        await refreshTask.value
        #expect(controller.isRedeemingCode == false)
        #expect(controller.isPro == true)
    }

    @Test("isRedeemingCode tracks overlapping tokens and resets cleanly")
    func isRedeemingCodeTokenLifecycle() {
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(service: service, openURL: { _ in })

        #expect(controller.isRedeemingCode == false)

        let first = controller.beginRedeemingCode()
        #expect(controller.isRedeemingCode == true)

        let second = controller.beginRedeemingCode()
        #expect(controller.isRedeemingCode == true)

        controller.endRedeemingCode(first)
        #expect(controller.isRedeemingCode == true)

        // Ending an already-ended token is a no-op.
        controller.endRedeemingCode(first)
        #expect(controller.isRedeemingCode == true)

        controller.endRedeemingCode(second)
        #expect(controller.isRedeemingCode == false)

        // reset clears active tokens and ignores stale completions afterwards.
        let beforeReset = controller.beginRedeemingCode()
        controller.reset()
        #expect(controller.isRedeemingCode == false)

        let afterReset = controller.beginRedeemingCode()
        controller.endRedeemingCode(beforeReset)
        #expect(controller.isRedeemingCode == true)
        controller.endRedeemingCode(afterReset)
        #expect(controller.isRedeemingCode == false)
    }

    @Test("reset clears pending external redemption state")
    func resetClearsPendingRedemption() async {
        let service = CountingPaywallService(onCustomerInfo: { .free })
        let controller = PaywallController(service: service, openURL: { _ in })

        await controller.openRedeemCode(appID: "123")
        #expect(controller.isAwaitingExternalRedemption == true)

        controller.reset()
        #expect(controller.isAwaitingExternalRedemption == false)
    }

    @Test("scheduleRedemptionRefresh always delivers onFinished on completion, supersession, reset, and deinit")
    func scheduleRedemptionRefreshAlwaysDeliversCompletion() async {
        // 1. Normal completion clears isRedeemingCode before invoking onFinished.
        do {
            let refreshCalls = Mutex(0)
            let beforeRefreshRan = Mutex(false)
            let service = CountingPaywallService(
                onCustomerInfo: {
                    refreshCalls.withLock { $0 += 1 }
                    return EntitlementSnapshot(isPro: true)
                }
            )
            let controller = PaywallController(service: service, openURL: { _ in })
            var sawRedeemingInCallback: Bool?
            var finished = false

            controller.scheduleRedemptionRefresh(
                beforeRefresh: {
                    beforeRefreshRan.withLock { $0 = true }
                },
                onFinished: {
                    sawRedeemingInCallback = controller.isRedeemingCode
                    finished = true
                }
            )
            #expect(controller.isRedeemingCode == true)

            for _ in 0..<200 where !finished {
                await Task.yield()
            }
            #expect(finished == true)
            #expect(beforeRefreshRan.withLock { $0 } == true)
            #expect(refreshCalls.withLock { $0 } == 1)
            #expect(sawRedeemingInCallback == false)
            #expect(controller.isRedeemingCode == false)
        }

        // 2. Superseded refresh task still invokes its onFinished callback.
        do {
            let firstRefreshGate = RedemptionAsyncGate()
            let refreshCount = Mutex(0)
            let service = CountingPaywallService(
                onCustomerInfo: {
                    let call = refreshCount.withLock {
                        $0 += 1
                        return $0
                    }
                    if call == 1 {
                        await firstRefreshGate.wait()
                    }
                    return EntitlementSnapshot(isPro: true)
                }
            )
            let controller = PaywallController(service: service, openURL: { _ in })
            var firstFinished = false
            var secondFinished = false

            controller.scheduleRedemptionRefresh(onFinished: { firstFinished = true })
            await firstRefreshGate.waitUntilParked()

            controller.scheduleRedemptionRefresh(onFinished: { secondFinished = true })
            await firstRefreshGate.release()

            for _ in 0..<200 where !firstFinished || !secondFinished {
                await Task.yield()
            }
            #expect(firstFinished == true)
            #expect(secondFinished == true)
            #expect(controller.isRedeemingCode == false)
        }

        // 3. reset() cancelling an in-flight refresh still invokes onFinished.
        do {
            let refreshGate = RedemptionAsyncGate()
            let service = CountingPaywallService(
                onCustomerInfo: {
                    await refreshGate.wait()
                    return .free
                }
            )
            let controller = PaywallController(service: service, openURL: { _ in })
            var finished = false

            controller.scheduleRedemptionRefresh(onFinished: { finished = true })
            await refreshGate.waitUntilParked()

            controller.reset()
            await refreshGate.release()

            for _ in 0..<200 where !finished {
                await Task.yield()
            }
            #expect(finished == true)
            #expect(controller.isRedeemingCode == false)
        }

        // 4. Controller deallocation during beforeRefresh still invokes onFinished.
        do {
            let beforeGate = RedemptionAsyncGate()
            var finished = false
            var controller: PaywallController? = PaywallController(
                service: CountingPaywallService(onCustomerInfo: { .free }),
                openURL: { _ in }
            )
            controller?.scheduleRedemptionRefresh(
                beforeRefresh: {
                    await beforeGate.wait()
                },
                onFinished: {
                    finished = true
                }
            )
            await beforeGate.waitUntilParked()
            controller = nil
            await beforeGate.release()

            for _ in 0..<200 where !finished {
                await Task.yield()
            }
            #expect(finished == true)
        }
    }

    @Test("performOfferCodeRedemption classifies outcomes, tracks isRedeemingCode, and skips refresh on cancel")
    func performOfferCodeRedemptionSemantics() async {
        struct SheetError: Error, Equatable {}
        struct SimulatedStoreCancelError: Error {}

        let refreshCalls = Mutex(0)
        let service = CountingPaywallService(
            onCustomerInfo: {
                let count = refreshCalls.withLock {
                    $0 += 1
                    return $0
                }
                return EntitlementSnapshot(isPro: count >= 1)
            }
        )
        let controller = PaywallController(service: service, openURL: { _ in })

        // 1. Redeemed with verified productID and finish closure.
        let finishedTransaction = Mutex(false)
        var sawRedeemingDuringPresent = false
        let redeemedOutcome = await controller.performOfferCodeRedemption {
            sawRedeemingDuringPresent = controller.isRedeemingCode
            return .redeemed(
                productID: "com.example.pro",
                finish: { finishedTransaction.withLock { $0 = true } }
            )
        }
        #expect(sawRedeemingDuringPresent == true)
        #expect(controller.isRedeemingCode == false)
        #expect(finishedTransaction.withLock { $0 } == true)
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isPro == true)
        if case .redeemed(let productID) = redeemedOutcome {
            #expect(productID == "com.example.pro")
        } else {
            Issue.record("Expected .redeemed, got \(redeemedOutcome)")
        }

        // 2. Non-cancellation thrown error still refreshes and surfaces .failed.
        let failedOutcome = await controller.performOfferCodeRedemption {
            throw SheetError()
        }
        #expect(refreshCalls.withLock { $0 } == 2)
        #expect(controller.isRedeemingCode == false)
        if case .failed(let error) = failedOutcome {
            #expect(error is SheetError)
        } else {
            Issue.record("Expected .failed, got \(failedOutcome)")
        }

        // 3. Returned .failed (e.g. unverified transaction) refreshes and surfaces .failed.
        let unverifiedOutcome = await controller.performOfferCodeRedemption {
            .failed(SheetError())
        }
        #expect(refreshCalls.withLock { $0 } == 3)
        if case .failed(let error) = unverifiedOutcome {
            #expect(error is SheetError)
        } else {
            Issue.record("Expected .failed, got \(unverifiedOutcome)")
        }

        // 4. CancellationError skips refresh and surfaces .cancelled.
        let cancelOutcome = await controller.performOfferCodeRedemption {
            throw CancellationError()
        }
        #expect(refreshCalls.withLock { $0 } == 3)
        #expect(controller.isRedeemingCode == false)
        if case .cancelled = cancelOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(cancelOutcome)")
        }

        // 5. Custom cancellation predicate skips refresh and surfaces .cancelled.
        let storeCancelOutcome = await controller.performOfferCodeRedemption(
            isCancellation: { $0 is SimulatedStoreCancelError },
            {
                throw SimulatedStoreCancelError()
            }
        )
        #expect(refreshCalls.withLock { $0 } == 3)
        if case .cancelled = storeCancelOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(storeCancelOutcome)")
        }

        // 6. Task cancellation during presentation skips refresh and surfaces .cancelled.
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let cancelledTask = Task {
            await controller.performOfferCodeRedemption {
                startedContinuation.yield(())
                startedContinuation.finish()
                try await Task.sleep(for: .seconds(30))
                return .redeemed(productID: nil, finish: nil)
            }
        }
        for await _ in started {}
        cancelledTask.cancel()
        let taskCancelOutcome = await cancelledTask.value
        #expect(refreshCalls.withLock { $0 } == 3)
        #expect(controller.isRedeemingCode == false)
        if case .cancelled = taskCancelOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(taskCancelOutcome)")
        }

        // 7. Pre-cancelled task does not invoke presenter or refresh.
        var presenterInvoked = false
        let preCancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await controller.performOfferCodeRedemption {
                presenterInvoked = true
                return .redeemed(productID: nil, finish: nil)
            }
        }
        let preCancelledOutcome = await preCancelledTask.value
        #expect(presenterInvoked == false)
        #expect(refreshCalls.withLock { $0 } == 3)
        if case .cancelled = preCancelledOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(preCancelledOutcome)")
        }
    }

    #if os(macOS) && canImport(AppKit)
    @Test("macOS app activation notification automatically refreshes entitlements once")
    func macOSForegroundActivationRefreshesOnce() async {
        let center = NotificationCenter()
        let refreshCalls = Mutex(0)
        let service = CountingPaywallService(
            onCustomerInfo: {
                refreshCalls.withLock { $0 += 1 }
                return EntitlementSnapshot(isPro: true)
            }
        )
        let controller = PaywallController(
            service: service,
            openURL: { _ in true },
            notificationCenter: center
        )

        #expect(PaywallController.isRedeemCodeSupported == true)

        await controller.openRedeemCode(appID: "123456")
        #expect(controller.isAwaitingExternalRedemption == true)

        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<100 where refreshCalls.withLock({ $0 }) == 0 || controller.isLoading {
            await Task.yield()
        }

        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isPro == true)
        #expect(controller.isAwaitingExternalRedemption == false)

        // Subsequent activation does not refresh again.
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(refreshCalls.withLock { $0 } == 1)

        // Reset before activation disarms the observer.
        await controller.openRedeemCode(appID: "123456")
        controller.reset()
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(refreshCalls.withLock { $0 } == 1)
    }
    #endif
}

private actor RedemptionAsyncGate {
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

private struct CountingPaywallService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot

    func customerInfo() async throws -> EntitlementSnapshot {
        try await onCustomerInfo()
    }

    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        try await onCustomerInfo()
    }
}
