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
