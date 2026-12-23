//
//  FeatureFlagsControllerTests.swift
//  FeatureFlagsTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing
@testable import FeatureFlags
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("FeatureFlagsController")
@MainActor
struct FeatureFlagsControllerTests {
    @Test("refresh updates config, respects refreshPolicy cooldown, and persists cache")
    func refreshAndCaching() async {
        let store = InMemoryKeyValueStore()
        let fetchedConfig = FeatureFlagsConfig(version: 1, flags: ["beta": .boolean(rollout: 100)])
        let service = MockFeatureFlagsService(outcome: .success(fetchedConfig))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)

        let controller = FeatureFlagsController(
            service: service,
            keyValueStore: store,
            deviceID: "device-1",
            refreshPolicy: .automatic(minInterval: .seconds(300)),
            now: { clock.withLock { $0 } }
        )
        var mono = ContinuousClock.now
        controller.monotonicNow = { mono }

        let beta = BoolFlag("beta", default: false)
        #expect(controller.isEnabled(beta) == false)

        await controller.refresh()
        await controller.flush()
        #expect(service.fetchCount == 1)
        #expect(controller.isEnabled(beta) == true)
        #expect(controller.lastFetchedAt == t0)
        #expect(controller.lastFetchError == nil)
        #expect(store.value(.featureFlagsConfigV3)?.config == fetchedConfig)

        // Within minimumFetchInterval: skipped unless forced.
        mono = mono + .seconds(30)
        await controller.refresh(force: false)
        #expect(service.fetchCount == 1)

        await controller.refresh(force: true)
        #expect(service.fetchCount == 2)
    }

    @Test("failed refresh surfaces lastFetchError and suppresses CancellationError")
    func diagnosticsAndCancellation() async {
        let store = InMemoryKeyValueStore()
        let service = MockFeatureFlagsService(outcome: .failure(URLError(.cannotFindHost)))
        let controller = FeatureFlagsController(
            service: service,
            keyValueStore: store,
            deviceID: "device-1"
        )

        await controller.refresh()
        let firstError = controller.lastFetchError
        #expect(firstError != nil)
        #expect(controller.isFetching == false)

        service.outcome = .failure(CancellationError())
        await controller.refresh(force: true)
        #expect(controller.lastFetchError == firstError)
        #expect(controller.isFetching == false)
    }

    @Test("recordExposure deduplicates per (bucketingID, flag, value) and resetExposures re-arms")
    func exposureDeduplicationAndReset() {
        enum Layout: String, Sendable { case control, treatment }

        let store = InMemoryKeyValueStore()
        let config = FeatureFlagsConfig(
            version: 1,
            flags: [
                "checkout": .boolean(rollout: 100),
                "layout": .variant(variants: [FlagDefinition.Variant(value: "treatment", weight: 100)]),
                "limit": .value(.int(42)),
            ]
        )
        let exposures = Mutex<[FlagExposure]>([])
        let controller = FeatureFlagsController(
            service: StaticFeatureFlagsService(config: config),
            keyValueStore: store,
            deviceID: "device-1",
            userID: "user-1",
            defaultConfig: config,
            onExposure: { exposure in
                exposures.withLock { $0.append(exposure) }
            }
        )

        let checkout = BoolFlag("checkout", default: false)
        let layout = VariantFlag("layout", default: Layout.control)
        let limit = ValueFlag<Int>("limit", default: 10)

        controller.recordExposure(of: checkout)
        controller.recordExposure(of: checkout)
        controller.recordExposure(of: layout)
        controller.recordExposure(of: limit)

        #expect(
            exposures.withLock { $0 } == [
                FlagExposure(key: "checkout", value: .bool(true), bucketingID: "user-1"),
                FlagExposure(key: "layout", value: .string("treatment"), bucketingID: "user-1"),
                FlagExposure(key: "limit", value: .int(42), bucketingID: "user-1"),
            ]
        )

        // Changing local override changes evaluated value -> records a new exposure.
        controller.setOverride(.bool(false), for: "checkout")
        controller.recordExposure(of: checkout)
        #expect(exposures.withLock { $0 }.count == 4)

        controller.removeOverride(for: "checkout")
        controller.clearOverrides()
        #expect(controller.localOverrides.isEmpty)

        controller.resetExposures()
        #expect(controller.exposureEpoch == 1)
        controller.recordExposure(of: checkout)
        #expect(exposures.withLock { $0 }.count == 5)
    }

    @Test("pre-cancelled refresh(force:) skips network work and does not cancel an in-flight refresh")
    func preCancelledForceRefreshLeavesInFlightUntouched() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let releaseStream = AsyncStream<Void>.makeStream()
        let fetchCount = Mutex(0)
        let fetchedConfig = FeatureFlagsConfig(version: 1, flags: ["beta": .boolean(rollout: 100)])

        struct GatedFeatureFlagsService: FeatureFlagsService {
            let onFetch: @Sendable () async throws -> FeatureFlagsConfig
            func fetch() async throws -> FeatureFlagsConfig { try await onFetch() }
        }

        let service = GatedFeatureFlagsService {
            let count = fetchCount.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                entered.continuation.yield()
                var releaseIter = releaseStream.stream.makeAsyncIterator()
                _ = await releaseIter.next()
                try Task.checkCancellation()
            }
            return fetchedConfig
        }
        let controller = FeatureFlagsController(
            service: service,
            keyValueStore: InMemoryKeyValueStore(),
            deviceID: "device-1"
        )

        // Idle pre-cancelled call does nothing.
        let idleTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.refresh(force: true)
        }
        await idleTask.value
        #expect(fetchCount.withLock { $0 } == 0)
        #expect(controller.isFetching == false)

        // Live refresh remains undisturbed by pre-cancelled force refresh.
        let liveTask = Task { await controller.refresh(force: true) }
        var enteredIter = entered.stream.makeAsyncIterator()
        _ = await enteredIter.next()
        entered.continuation.finish()

        let cancelledForce = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.refresh(force: true)
        }
        await cancelledForce.value
        #expect(controller.isFetching == true)
        #expect(fetchCount.withLock { $0 } == 1)

        releaseStream.continuation.yield()
        releaseStream.continuation.finish()
        await liveTask.value
        #expect(controller.isFetching == false)
        #expect(controller.isEnabled(BoolFlag("beta", default: false)) == true)
    }
}
