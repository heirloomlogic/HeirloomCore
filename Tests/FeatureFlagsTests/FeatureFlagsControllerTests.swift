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
}
