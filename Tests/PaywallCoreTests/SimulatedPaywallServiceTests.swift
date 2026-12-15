//
//  SimulatedPaywallServiceTests.swift
//  PaywallCoreTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import PaywallCore

@Suite("SimulatedPaywallService")
struct SimulatedPaywallServiceTests {
    @Test("starts free by default")
    func startsFree() async throws {
        let service = SimulatedPaywallService()
        let snapshot = try await service.customerInfo()
        #expect(snapshot == EntitlementSnapshot())
    }

    @Test("customerInfoStream yields the current snapshot immediately")
    func streamYieldsCurrentImmediately() async throws {
        let service = SimulatedPaywallService(isPro: true)
        var iterator = service.customerInfoStream().makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == EntitlementSnapshot(isPro: true))
    }

    @Test("grantPro pushes a pro snapshot to a live subscriber")
    func grantProBroadcasts() async throws {
        let service = SimulatedPaywallService()
        var iterator = service.customerInfoStream().makeAsyncIterator()
        _ = await iterator.next()  // initial free snapshot

        await service.grantPro()
        let next = await iterator.next()
        #expect(next == EntitlementSnapshot(isPro: true))
    }

    @Test("grantTrial yields an active trial that satisfies the gate and survives refresh")
    func grantTrialSurvivesRefresh() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let service = SimulatedPaywallService(now: { fixedDate })
        await service.grantTrial(duration: .seconds(7 * 86_400))
        let refreshed = try await service.customerInfo()
        #expect(refreshed.isPro == false)
        #expect(refreshed.hasPermanentLicense == false)
        #expect(refreshed.isPaid == false)
        #expect(refreshed.trial.isActive == true)
        #expect(refreshed.isGateSatisfied == true)
        #expect(refreshed.trial.daysRemaining(from: fixedDate) == 7)
    }

    @Test("expireTrial transitions to expired trial and drops gate satisfaction")
    func expireTrialDropsGate() async throws {
        let service = SimulatedPaywallService()
        await service.grantTrial()
        await service.expireTrial()
        let snapshot = try await service.customerInfo()
        #expect(snapshot.trial.isExpired == true)
        #expect(snapshot.isGateSatisfied == false)
        #expect(snapshot.isPaid == false)
    }

    @Test("grantPermanentLicense and setFree update entitlement")
    func permanentAndFree() async throws {
        let service = SimulatedPaywallService()
        await service.grantPermanentLicense()
        #expect(try await service.customerInfo() == EntitlementSnapshot(hasPermanentLicense: true))

        await service.setFree()
        #expect(try await service.customerInfo() == EntitlementSnapshot())
    }

    @Test("restorePurchases throws when restore is set to fail")
    func restoreFails() async throws {
        let service = SimulatedPaywallService(isPro: true)
        await service.setRestoreShouldFail(true)
        await #expect(throws: SimulatedPaywallError.self) {
            try await service.restorePurchases()
        }
    }

    @Test("restorePurchases returns the current snapshot on success")
    func restoreSucceeds() async throws {
        let service = SimulatedPaywallService()
        await service.grantPro()
        let restored = try await service.restorePurchases()
        #expect(restored == EntitlementSnapshot(isPro: true))
    }

    @Test("customerInfo throws when refresh is set to fail")
    func refreshFails() async throws {
        let service = SimulatedPaywallService()
        await service.setRefreshShouldFail(true)
        await #expect(throws: SimulatedPaywallError.self) {
            try await service.customerInfo()
        }
    }

    @Test("artificialDelay actually delays customerInfo")
    func artificialDelayApplies() async throws {
        let service = SimulatedPaywallService()
        await service.setArtificialDelay(.milliseconds(80))
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try await service.customerInfo()
        }
        #expect(elapsed >= .milliseconds(80))
    }

    @Test("read-only getters reflect current simulation settings")
    func simulationGettersReflectUpdates() async {
        let service = SimulatedPaywallService()
        #expect(await service.restoreShouldFail == false)
        #expect(await service.refreshShouldFail == false)
        #expect(await service.artificialDelay == .zero)

        await service.setRestoreShouldFail(true)
        await service.setRefreshShouldFail(true)
        await service.setArtificialDelay(.milliseconds(250))

        #expect(await service.restoreShouldFail == true)
        #expect(await service.refreshShouldFail == true)
        #expect(await service.artificialDelay == .milliseconds(250))
    }

    @Test("setPro and setPermanentLicense mutate single bits atomically without clobbering")
    func atomicBitMutatorsPreserveSiblingBit() async throws {
        let service = SimulatedPaywallService()

        async let pro: Void = service.setPro(true)
        async let license: Void = service.setPermanentLicense(true)
        _ = await (pro, license)

        #expect(try await service.customerInfo() == EntitlementSnapshot(isPro: true, hasPermanentLicense: true))

        await service.setPro(false)
        #expect(try await service.customerInfo() == EntitlementSnapshot(isPro: false, hasPermanentLicense: true))

        await service.setPermanentLicense(false)
        #expect(try await service.customerInfo() == EntitlementSnapshot())
    }

    @Test("SimulatedPaywallError provides human-readable LocalizedError descriptions")
    func simulatedErrorsProvideDescriptions() {
        #expect(SimulatedPaywallError.restoreFailed.errorDescription == "Simulated restore failure.")
        #expect(SimulatedPaywallError.refreshFailed.errorDescription == "Simulated refresh failure.")
        #expect(SimulatedPaywallError.restoreFailed.localizedDescription == "Simulated restore failure.")
        #expect(SimulatedPaywallError.refreshFailed.localizedDescription == "Simulated refresh failure.")
    }

    @Test("cancelling stream immediately before registration does not break subsequent streams")
    func immediateStreamCancellationDoesNotLeak() async throws {
        let service = SimulatedPaywallService()

        // Create and drop streams immediately before registration runs on the actor.
        for _ in 0..<20 {
            _ = service.customerInfoStream()
        }

        var iterator = service.customerInfoStream().makeAsyncIterator()
        #expect(await iterator.next() == EntitlementSnapshot())

        await service.grantPro()
        #expect(await iterator.next() == EntitlementSnapshot(isPro: true))
    }

    @Test("deinit finishes active customerInfoStream subscribers")
    func deinitFinishesStreams() async throws {
        var service: SimulatedPaywallService? = SimulatedPaywallService(isPro: true)
        let stream = try #require(service?.customerInfoStream())
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == EntitlementSnapshot(isPro: true))

        service = nil
        let next = await iterator.next()
        #expect(next == nil)
    }
}

@Suite("SimulatedPaywallService + PaywallController integration")
@MainActor
struct SimulatedPaywallServiceIntegrationTests {
    @Test("granting pro flows a customerInfo update into PaywallController")
    func grantProReachesController() async throws {
        let service = SimulatedPaywallService()
        await service.grantPro()
        let controller = PaywallController(service: service, openURL: { _ in })

        await controller.refresh()
        #expect(controller.isPro == true)
    }

    @Test("a simulated refresh failure surfaces as a controller error")
    func refreshFailureSurfaces() async throws {
        let service = SimulatedPaywallService()
        await service.setRefreshShouldFail(true)
        let controller = PaywallController(service: service, openURL: { _ in })

        await controller.refresh()
        #expect(controller.error != nil)
        #expect(controller.isLoading == false)
    }

    @Test("artificialDelay clamps negative inputs and active trial expires once deadline passes")
    func artificialDelayClampAndTrialExpirationOnRead() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = Mutex(start)
        let service = SimulatedPaywallService(now: { clock.withLock { $0 } })

        await service.setArtificialDelay(.seconds(-5))
        #expect(await service.artificialDelay == .zero)

        await service.grantTrial(duration: .seconds(3_600))
        let duringTrial = try await service.customerInfo()
        #expect(duringTrial.trial == .active(startedAt: start, expiresAt: start.addingTimeInterval(3_600)))

        clock.withLock { $0 = start.addingTimeInterval(3_601) }
        let afterDeadline = try await service.customerInfo()
        #expect(afterDeadline.trial == .expired(endedAt: start.addingTimeInterval(3_600)))
    }

    @Test("setPro and setPermanentLicense clear active trials, and resolvedSnapshot clears isPro when trial expires")
    func activeTrialClearsOnUpgradeAndExpiry() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let clock = Mutex(start)
        let service = SimulatedPaywallService(now: { clock.withLock { $0 } })

        await service.grantTrial(duration: .seconds(3_600))
        await service.setPro(true)
        let proSnapshot = try await service.customerInfo()
        #expect(proSnapshot.isPro == true)
        #expect(proSnapshot.trial == .none)

        await service.setFree()
        await service.grantTrial(duration: .seconds(3_600))
        await service.setPermanentLicense(true)
        let lifetimeSnapshot = try await service.customerInfo()
        #expect(lifetimeSnapshot.hasPermanentLicense == true)
        #expect(lifetimeSnapshot.trial == .none)

        // Simulate a stale state carrying both `isPro: true` and an expired trial
        // (e.g., introductory subscription trial whose expiration passed).
        await service.setEntitlement(
            isPro: true,
            hasPermanentLicense: false,
            isInBillingGracePeriod: true,
            trial: .active(startedAt: start, expiresAt: start.addingTimeInterval(600))
        )
        clock.withLock { $0 = start.addingTimeInterval(601) }
        let expiredSnapshot = try await service.customerInfo()
        #expect(expiredSnapshot.isPro == false)
        #expect(expiredSnapshot.isInBillingGracePeriod == false)
        #expect(expiredSnapshot.trial == .expired(endedAt: start.addingTimeInterval(600)))
    }

    @Test("setters preserve elapsed trial expiration and normalize billing grace period pro entitlement")
    func settersPreserveElapsedTrialAndNormalizeBillingGrace() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)

        for applySetter in [
            { @Sendable (s: SimulatedPaywallService) async in await s.setPro(false) },
            { @Sendable (s: SimulatedPaywallService) async in await s.setPermanentLicense(false) },
            { @Sendable (s: SimulatedPaywallService) async in await s.setBillingGracePeriod(false) },
            { @Sendable (s: SimulatedPaywallService) async in await s.setPro(true) },
        ] {
            let clock = Mutex(start)
            let service = SimulatedPaywallService(now: { clock.withLock { $0 } })
            await service.grantTrial(duration: .seconds(600))
            var iterator = service.customerInfoStream().makeAsyncIterator()
            let initial = await iterator.next()
            #expect(initial?.trial.isActive == true)

            // Advance past expiry without calling customerInfo() or re-subscribing first.
            clock.withLock { $0 = start.addingTimeInterval(601) }
            await applySetter(service)
            let next = await iterator.next()
            #expect(next?.trial == .expired(endedAt: expiry))
        }

        let graceService = SimulatedPaywallService()
        await graceService.setEntitlement(
            isPro: false,
            hasPermanentLicense: false,
            isInBillingGracePeriod: true
        )
        let normalized = try await graceService.customerInfo()
        #expect(normalized.isInBillingGracePeriod == true)
        #expect(normalized.isPro == true)
    }

    @Test("setTrial with already-expired active trial broadcasts expired snapshot")
    func setTrialWithExpiredActiveBroadcastsExpired() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)
        let service = SimulatedPaywallService(now: { expiry.addingTimeInterval(10) })
        var iterator = service.customerInfoStream().makeAsyncIterator()
        _ = await iterator.next()

        await service.setTrial(.active(startedAt: start, expiresAt: expiry))
        let streamed = await iterator.next()
        #expect(streamed?.trial == .expired(endedAt: expiry))
        #expect(streamed?.isGateSatisfied == false)
    }

    @Test("setTrial clears billing grace period when setting an active trial and preserves it otherwise")
    func setTrialClearsBillingGraceOnlyWhenActive() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)
        let service = SimulatedPaywallService(
            isPro: true,
            hasPermanentLicense: true,
            isInBillingGracePeriod: true,
            now: { start }
        )

        await service.setTrial(.expired(endedAt: start.addingTimeInterval(-10)))
        let afterExpired = try await service.customerInfo()
        #expect(afterExpired.isInBillingGracePeriod == true)
        #expect(afterExpired.isPro == true)
        #expect(afterExpired.hasPermanentLicense == true)

        await service.setTrial(.none)
        let afterNone = try await service.customerInfo()
        #expect(afterNone.isInBillingGracePeriod == true)

        await service.setTrial(.active(startedAt: start, expiresAt: expiry))
        let afterActive = try await service.customerInfo()
        #expect(afterActive.isInBillingGracePeriod == false)
        #expect(afterActive.isPro == true)
        #expect(afterActive.hasPermanentLicense == true)
        #expect(afterActive.trial == .active(startedAt: start, expiresAt: expiry))
    }

    @Test("init normalizes expired active trial and grantTrial/expireTrial preserve permanent license")
    func initNormalizesExpiredAndTrialPreservesPermanentLicense() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)
        let expiredInit = SimulatedPaywallService(
            isPro: true,
            hasPermanentLicense: true,
            isInBillingGracePeriod: true,
            trial: .active(startedAt: start, expiresAt: expiry),
            now: { expiry.addingTimeInterval(5) }
        )
        let initial = try await expiredInit.customerInfo()
        #expect(initial.isPro == false)
        #expect(initial.isInBillingGracePeriod == false)
        #expect(initial.hasPermanentLicense == true)
        #expect(initial.trial == .expired(endedAt: expiry))

        let clock = Mutex(start)
        let service = SimulatedPaywallService(
            hasPermanentLicense: true,
            now: { clock.withLock { $0 } }
        )
        await service.grantTrial(duration: .seconds(600))
        let duringTrial = try await service.customerInfo()
        #expect(duringTrial.hasPermanentLicense == true)
        #expect(duringTrial.trial.isActive == true)

        await service.expireTrial()
        let afterExpire = try await service.customerInfo()
        #expect(afterExpire.hasPermanentLicense == true)
        #expect(afterExpire.trial.isExpired == true)
    }

    @Test("live trialExpiryTask broadcasts expired snapshot when sleep completes")
    func liveTrialExpiryTaskBroadcastsExpiration() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)
        let clock = Mutex(start)
        let sleepGate = TestSleepGate()
        defer { Task { await sleepGate.release() } }
        let service = SimulatedPaywallService(
            now: { clock.withLock { $0 } },
            sleep: { _ in try await sleepGate.wait() }
        )

        let reader = TestSnapshotStream()
        defer { Task { await reader.stop() } }
        await reader.start(service.customerInfoStream())
        _ = try await reader.next()  // initial free snapshot

        let grantTask = Task { await service.grantTrial(duration: .seconds(600)) }
        defer { grantTask.cancel() }
        try await sleepGate.waitUntilSleeping()
        await grantTask.value
        let active = try await reader.next()
        #expect(active?.trial == .active(startedAt: start, expiresAt: expiry))

        clock.withLock { $0 = expiry.addingTimeInterval(1) }
        await sleepGate.release()

        let expired = try await reader.next()
        #expect(expired?.trial == .expired(endedAt: expiry))
        #expect(expired?.isPro == false)
    }

    @Test("live trialExpiryTask reacts to >60s backward clock rollback and evaluates expired")
    func liveTrialExpiryTaskReactsToClockRollback() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(600)
        let clock = Mutex(start)
        let sleepGate = TestSleepGate()
        defer { Task { await sleepGate.release() } }
        let service = SimulatedPaywallService(
            now: { clock.withLock { $0 } },
            sleep: { _ in try await sleepGate.wait() }
        )

        let reader = TestSnapshotStream()
        defer { Task { await reader.stop() } }
        await reader.start(service.customerInfoStream())
        _ = try await reader.next()

        let grantTask = Task { await service.grantTrial(duration: .seconds(600)) }
        defer { grantTask.cancel() }
        try await sleepGate.waitUntilSleeping()
        await grantTask.value
        let active = try await reader.next()
        #expect(active?.trial == .active(startedAt: start, expiresAt: expiry))

        // Simulate user rolling the system clock back by 2 hours while trial timer sleeps.
        clock.withLock { $0 = start.addingTimeInterval(-7_200) }
        await sleepGate.release()

        let expired = try await reader.next()
        #expect(expired?.trial == .expired(endedAt: expiry))
        #expect(expired?.isPro == false)
    }

    @Test("live trialExpiryTask advances lastWallClock monotonically across sleep to catch rollback")
    func liveTrialExpiryTaskDetectsRollbackAcrossMonotonicSleep() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(7_200)
        let clock = Mutex(start)
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let sleepGate = TestSleepGate()
        defer { Task { await sleepGate.release() } }
        let service = SimulatedPaywallService(
            now: { clock.withLock { $0 } },
            sleep: { _ in try await sleepGate.wait() },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        let reader = TestSnapshotStream()
        defer { Task { await reader.stop() } }
        await reader.start(service.customerInfoStream())
        _ = try await reader.next()

        let grantTask = Task { await service.grantTrial(duration: .seconds(7_200)) }
        defer { grantTask.cancel() }
        try await sleepGate.waitUntilSleeping()
        await grantTask.value
        let active = try await reader.next()
        #expect(active?.trial == .active(startedAt: start, expiresAt: expiry))

        // During a 3600s monotonic sleep out of a 7200s budget, user rewinds wall clock back to
        // start + 60s. remainingBudget is still positive (3600s), so expiry must come strictly
        // from advancing lastWallClock by elapsed monotonic time before rollback comparison.
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(3_600)) }
        clock.withLock { $0 = start.addingTimeInterval(60) }
        await sleepGate.release()

        let expired = try await reader.next()
        #expect(expired?.trial == .expired(endedAt: expiry))
        #expect(expired?.isPro == false)
    }

    @Test("live trialExpiryTask expires when monotonic budget reaches zero despite sub-tolerance wall-clock rewind")
    func liveTrialExpiryTaskExpiresOnMonotonicBudgetExhaustionWithSubToleranceRewind() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(3_600)
        let clock = Mutex(start)
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let sleepGate = TestSleepGate()
        defer { Task { await sleepGate.release() } }
        let service = SimulatedPaywallService(
            now: { clock.withLock { $0 } },
            sleep: { _ in try await sleepGate.wait() },
            monotonicNow: { monotonicClock.withLock { $0 } }
        )

        let reader = TestSnapshotStream()
        defer { Task { await reader.stop() } }
        await reader.start(service.customerInfoStream())
        _ = try await reader.next()

        let grantTask = Task { await service.grantTrial(duration: .seconds(3_600)) }
        defer { grantTask.cancel() }
        try await sleepGate.waitUntilSleeping()
        await grantTask.value
        let active = try await reader.next()
        #expect(active?.trial == .active(startedAt: start, expiresAt: expiry))

        // Exhaust full 3600s monotonic budget while wall clock rewinds only 30s (< 60s rollback threshold).
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(3_600)) }
        clock.withLock { $0 = expiry.addingTimeInterval(-30) }
        await sleepGate.release()

        let expired = try await reader.next()
        #expect(expired?.trial == .expired(endedAt: expiry))
        #expect(expired?.isPro == false)
    }

    @Test(
        "live trialExpiryTask expires immediately when lastWallClock reaches expiry after forward jump and rewind"
    )
    func liveTrialExpiryTaskExpiresOnForwardJumpThenSubToleranceRewind() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = start.addingTimeInterval(7 * 86_400)
        let clock = Mutex(start)
        let monotonicBase = ContinuousClock.now
        let monotonicClock = Mutex(monotonicBase)
        let sleepCount = Mutex(0)
        let gate1 = TestSleepGate()
        let gate2 = TestSleepGate()
        defer {
            Task {
                await gate1.release()
                await gate2.release()
            }
        }
        let service = SimulatedPaywallService(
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

        let reader = TestSnapshotStream()
        defer { Task { await reader.stop() } }
        await reader.start(service.customerInfoStream())
        _ = try await reader.next()

        let grantTask = Task { await service.grantTrial(duration: .seconds(7 * 86_400)) }
        defer { grantTask.cancel() }
        try await gate1.waitUntilSleeping()
        await grantTask.value
        _ = try await reader.next()

        // Jump wall clock forward 6 days before waking chunk 1, so chunk 2 sleeps 1 day to reach expiry.
        clock.withLock { $0 = start.addingTimeInterval(6 * 86_400) }
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(86_400)) }
        await gate1.release()
        try await gate2.waitUntilSleeping()

        // Rewind wall clock 30s (< 60s rollback threshold) just as chunk 2 finishes 1 day later:
        // remainingBudget is 5 days and no rollback occurred, yet lastWallClock == expiry -> must expire without a 3rd sleep.
        monotonicClock.withLock { $0 = monotonicBase.advanced(by: .seconds(2 * 86_400)) }
        clock.withLock { $0 = expiry.addingTimeInterval(-30) }
        await gate2.release()

        let expired = try await reader.next()
        #expect(expired?.trial == .expired(endedAt: expiry))
        #expect(expired?.isPro == false)
        #expect(sleepCount.withLock { $0 } == 2)
    }

    @Test("sequentially allocated SimulatedPaywallService instances receive distinct instanceIDs")
    func sequentialServiceDeallocationsProduceDistinctInstanceIDs() {
        func allocateReleasedID() -> UUID {
            let service = SimulatedPaywallService()
            return service.instanceID
        }
        var ids: Set<UUID> = []
        for _ in 0..<16 {
            ids.insert(allocateReleasedID())
        }
        #expect(ids.count == 16)
    }
}

private struct SimulatedPaywallTimeoutError: Error {}

private actor TestSleepGate {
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
                throw SimulatedPaywallTimeoutError()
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

    private func cancelSleeper(id sleeperID: UUID) {
        sleepers.removeValue(forKey: sleeperID)?.resume(throwing: CancellationError())
    }

    private func cancelWaiter(id waiterID: UUID) {
        waiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
    }
}

private actor TestSnapshotStream {
    private var buffered: [EntitlementSnapshot] = []
    private var finished = false
    private var waiters: [UUID: CheckedContinuation<EntitlementSnapshot?, any Error>] = [:]
    private var waiterOrder: [UUID] = []
    private var consumer: Task<Void, Never>?

    func start(_ stream: AsyncStream<EntitlementSnapshot>) {
        consumer = Task {
            for await snapshot in stream {
                self.push(snapshot)
            }
            self.markFinished()
        }
    }

    func stop() {
        consumer?.cancel()
        consumer = nil
        markFinished()
    }

    func next(timeout: Duration = .seconds(10)) async throws -> EntitlementSnapshot? {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        if finished {
            return nil
        }
        let waiterID = UUID()
        return try await withThrowingTaskGroup(of: EntitlementSnapshot?.self) { group in
            group.addTask { try await self.waitNext(id: waiterID) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SimulatedPaywallTimeoutError()
            }
            defer { group.cancelAll() }
            guard let nextValue = try await group.next() else {
                throw SimulatedPaywallTimeoutError()
            }
            return nextValue
        }
    }

    private func waitNext(id waiterID: UUID) async throws -> EntitlementSnapshot? {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        if finished {
            return nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<EntitlementSnapshot?, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !buffered.isEmpty {
                    continuation.resume(returning: buffered.removeFirst())
                    return
                }
                if finished {
                    continuation.resume(returning: nil)
                    return
                }
                waiters[waiterID] = continuation
                waiterOrder.append(waiterID)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func push(_ snapshot: EntitlementSnapshot) {
        while !waiterOrder.isEmpty {
            let id = waiterOrder.removeFirst()
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume(returning: snapshot)
                return
            }
        }
        buffered.append(snapshot)
    }

    private func markFinished() {
        finished = true
        for continuation in waiters.values {
            continuation.resume(returning: nil)
        }
        waiters.removeAll()
        waiterOrder.removeAll()
    }

    private func cancelWaiter(id waiterID: UUID) {
        waiterOrder.removeAll { $0 == waiterID }
        waiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
    }
}
