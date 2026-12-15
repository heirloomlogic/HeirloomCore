//
//  RedeemCodeTests.swift
//  PaywallCoreTests
//
//  Tests cross-platform offer-code URL building, foreground entitlement
//  refresh bookkeeping, and offer-code presentation error/cancellation handling.
//

import Foundation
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

        await controller.openRedeemCode(appID: "987654321", code: "WELCOME")

        let expectedURL = try #require(
            URL(string: "https://apps.apple.com/redeem?ctx=offercodes&id=987654321&code=WELCOME")
        )
        #expect(openedURLs.withLock { $0 } == [expectedURL])
        #expect(controller.isAwaitingExternalRedemption == true)
        #expect(refreshCalls.withLock { $0 } == 0)

        await controller.refreshIfAwaitingExternalRedemption()
        #expect(controller.isAwaitingExternalRedemption == false)
        #expect(controller.isPro == true)
        #expect(refreshCalls.withLock { $0 } == 1)

        // Second foreground return must not trigger another refresh.
        await controller.refreshIfAwaitingExternalRedemption()
        #expect(refreshCalls.withLock { $0 } == 1)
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

    @Test("performOfferCodeRedemption refreshes on success and non-cancellation error, skips on cancel")
    func performOfferCodeRedemptionSemantics() async {
        struct SheetError: Error {}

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

        try? await controller.performOfferCodeRedemption {}
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isPro == true)

        do {
            try await controller.performOfferCodeRedemption {
                throw SheetError()
            }
            Issue.record("Expected SheetError to be rethrown")
        } catch is SheetError {
            #expect(refreshCalls.withLock { $0 } == 2)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        do {
            try await controller.performOfferCodeRedemption {
                throw CancellationError()
            }
            Issue.record("Expected CancellationError to be rethrown")
        } catch is CancellationError {
            #expect(refreshCalls.withLock { $0 } == 2)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let cancelledTask = Task {
            try await controller.performOfferCodeRedemption {
                startedContinuation.yield(())
                startedContinuation.finish()
                try await Task.sleep(for: .seconds(30))
            }
        }
        for await _ in started {}
        cancelledTask.cancel()
        _ = await cancelledTask.result
        #expect(refreshCalls.withLock { $0 } == 2)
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
            openURL: { _ in },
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
