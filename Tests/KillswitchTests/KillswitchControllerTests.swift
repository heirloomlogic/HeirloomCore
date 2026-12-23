//
//  KillswitchControllerTests.swift
//  KillswitchTests
//

import Foundation
import Synchronization
import Testing
@testable import Killswitch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("KillswitchController")
@MainActor
struct KillswitchControllerTests {
    @Test("hydrates verdict synchronously from cache when enabled")
    func hydratesSynchronously() {
        let blocked = KillswitchConfig(
            minimumSupportedVersion: "2.0.0",
            updateURL: "https://example.com/update"
        )
        let service = KillswitchService(
            fetch: { blocked },
            loadCached: { blocked },
            saveCached: { _ in },
            cacheLifetime: .seconds(60)
        )

        let controller = KillswitchController(
            service: service,
            appVersion: { "1.0.0" },
            hydrateFromCache: true,
            openURL: { _ in }
        )

        #expect(
            controller.verdict
                == .blocked(title: nil, message: nil, updateURL: URL(string: "https://example.com/update"))
        )
        #expect(controller.canOpenUpdateURL == true)
    }

    @Test("fetch evaluates remote config, updates diagnostics, and skips fresh cache unless forced")
    func fetchCachesAndForceRefreshes() async {
        let fetchCount = Mutex(0)
        let cached = Mutex<KillswitchConfig?>(nil)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)

        let service = KillswitchService(
            fetch: {
                let count = fetchCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count == 1 {
                    return KillswitchConfig(minimumSupportedVersion: "2.0.0")
                }
                return KillswitchConfig(minimumSupportedVersion: "1.0.0")
            },
            loadCached: { cached.withLock { $0 } },
            saveCached: { config in cached.withLock { $0 = config } },
            cacheLifetime: .seconds(60)
        )

        let controller = KillswitchController(
            service: service,
            appVersion: { "1.5.0" },
            now: { clock.withLock { $0 } },
            openURL: { _ in }
        )
        var mono = ContinuousClock.now
        controller.monotonicNow = { mono }

        await controller.fetch()
        #expect(fetchCount.withLock { $0 } == 1)
        #expect(controller.verdict == .blocked(title: nil, message: nil, updateURL: nil))
        #expect(controller.lastFetchedAt == t0)
        #expect(controller.lastFetchError == nil)
        #expect(controller.isFetching == false)

        // Within cacheLifetime without force: skips network fetch.
        clock.withLock { $0 = t0.addingTimeInterval(10) }
        mono = mono + .seconds(10)
        await controller.fetch(force: false)
        #expect(fetchCount.withLock { $0 } == 1)

        // Forced fetch bypasses freshness check.
        await controller.fetch(force: true)
        #expect(fetchCount.withLock { $0 } == 2)
        #expect(controller.verdict == .allowed)
    }

    @Test("fetch failure preserves verdict, records summary, and suppresses CancellationError")
    func diagnosticsAndCancellation() async {
        let errorToThrow = Mutex<any Error>(URLError(.cannotFindHost))
        let blocking = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let cached = Mutex<KillswitchConfig?>(blocking)

        let service = KillswitchService(
            fetch: { throw errorToThrow.withLock { $0 } },
            loadCached: { cached.withLock { $0 } },
            saveCached: { _ in },
            cacheLifetime: .seconds(60)
        )

        let controller = KillswitchController(
            service: service,
            appVersion: { "1.0.0" },
            openURL: { _ in }
        )
        #expect(controller.verdict == .blocked(title: nil, message: nil, updateURL: nil))

        await controller.fetch(force: true)
        #expect(controller.lastFetchError != nil)
        #expect(controller.verdict == .blocked(title: nil, message: nil, updateURL: nil))
        let recorded = controller.lastFetchError

        // CancellationError clears isFetching without mutating lastFetchError.
        errorToThrow.withLock { $0 = CancellationError() }
        await controller.fetch(force: true)
        #expect(controller.isFetching == false)
        #expect(controller.lastFetchError == recorded)
    }

    @Test("openUpdateURL invokes openURL only for safe URLs")
    func openUpdateURLChecksSafety() async {
        let opened = Mutex<[URL]>([])
        let service = KillswitchService(
            fetch: {
                KillswitchConfig(
                    minimumSupportedVersion: "2.0.0",
                    updateURL: "https://apps.apple.com/app/id1"
                )
            },
            loadCached: { nil },
            saveCached: { _ in },
            cacheLifetime: .seconds(60)
        )

        let controller = KillswitchController(
            service: service,
            appVersion: { "1.0.0" },
            openURL: { url in opened.withLock { $0.append(url) } }
        )
        await controller.openUpdateURL()
        #expect(opened.withLock { $0 }.isEmpty)

        await controller.fetch()
        #expect(controller.canOpenUpdateURL == true)
        await controller.openUpdateURL()
        #expect(opened.withLock { $0 } == [URL(static: "https://apps.apple.com/app/id1")])
    }

    @Test("pre-cancelled fetch(force:) skips network work and does not cancel an in-flight fetch")
    func preCancelledForceFetchLeavesInFlightUntouched() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let fetchCount = Mutex(0)
        let service = KillswitchService(
            fetch: {
                let count = fetchCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    entered.continuation.yield()
                    await withCheckedContinuation { continuation in
                        gate.withLock { $0 = continuation }
                    }
                    try Task.checkCancellation()
                }
                return KillswitchConfig(minimumSupportedVersion: "2.0.0")
            },
            loadCached: { nil },
            saveCached: { _ in },
            cacheLifetime: .seconds(60)
        )
        let controller = KillswitchController(service: service, appVersion: { "1.0.0" }, openURL: { _ in })

        // Idle pre-cancelled call does nothing.
        let idleTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.fetch(force: true)
        }
        await idleTask.value
        #expect(fetchCount.withLock { $0 } == 0)
        #expect(controller.isFetching == false)

        // Start a live fetch, then call force fetch from a pre-cancelled task.
        let liveTask = Task { await controller.fetch(force: true) }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        entered.continuation.finish()

        let cancelledForce = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.fetch(force: true)
        }
        await cancelledForce.value
        #expect(controller.isFetching == true)
        #expect(fetchCount.withLock { $0 } == 1)

        gate.withLock { $0 }?.resume()
        await liveTask.value
        #expect(controller.isFetching == false)
        #expect(controller.verdict == .blocked(title: nil, message: nil, updateURL: nil))
    }
}
