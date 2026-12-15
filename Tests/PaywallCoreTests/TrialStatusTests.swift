//
//  TrialStatusTests.swift
//  PaywallCoreTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import PaywallCore

@Suite("TrialStatus")
struct TrialStatusTests {
    @Test("none reports inactive, non-expired, and nil dates and remaining time")
    func noneProperties() {
        let status = TrialStatus.none
        #expect(status.isActive == false)
        #expect(status.isExpired == false)
        #expect(status.startedAt == nil)
        #expect(status.expiresAt == nil)
        #expect(status.timeRemaining(from: Date()) == nil)
        #expect(status.daysRemaining(from: Date()) == nil)
    }

    @Test("active computes remaining seconds and rounds partial days upward")
    func activeRemainingCalculations() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(14 * 86_400)
        let status = TrialStatus.active(startedAt: start, expiresAt: end)

        #expect(status.isActive == true)
        #expect(status.isExpired == false)
        #expect(status.startedAt == start)
        #expect(status.expiresAt == end)
        #expect(status.timeRemaining(from: start) == .seconds(14 * 86_400))
        #expect(status.daysRemaining(from: start) == 14)

        #expect(status.daysRemaining(from: end.addingTimeInterval(-1)) == 1)
        #expect(status.daysRemaining(from: end.addingTimeInterval(-86_400)) == 1)
        #expect(status.daysRemaining(from: end.addingTimeInterval(-86_401)) == 2)
        #expect(status.timeRemaining(from: end) == .zero)
        #expect(status.daysRemaining(from: end) == 0)
        #expect(status.daysRemaining(from: end.addingTimeInterval(3_600)) == 0)

        let farFuture = TrialStatus.active(startedAt: Date(timeIntervalSince1970: 0), expiresAt: .distantFuture)
        #expect(farFuture.timeRemaining(from: .distantPast) != nil)
    }

    @Test("expired reports endedAt and nil remaining duration")
    func expiredProperties() {
        let end = Date(timeIntervalSince1970: 2_000_000)
        let status = TrialStatus.expired(endedAt: end)
        #expect(status.isActive == false)
        #expect(status.isExpired == true)
        #expect(status.startedAt == nil)
        #expect(status.expiresAt == end)
        #expect(status.timeRemaining(from: end) == nil)
        #expect(status.daysRemaining(from: end) == nil)
    }

    @Test("TrialStatus round-trips through JSONEncoder and JSONDecoder")
    func codableRoundTrip() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(14 * 86_400)
        let cases: [TrialStatus] = [
            .none,
            .active(startedAt: start, expiresAt: end),
            .expired(endedAt: end),
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for original in cases {
            let data = try encoder.encode(original)
            let decoded = try decoder.decode(TrialStatus.self, from: data)
            #expect(decoded == original)
        }
    }

    @Test("CachedEntitlement decodes legacy JSON missing the trial field as .none")
    func cachedEntitlementDecodesLegacyPayload() throws {
        let json = #"{"isPro":true,"hasPermanentLicense":false,"cachedAt":0}"#
        let decoded = try JSONDecoder().decode(CachedEntitlement.self, from: Data(json.utf8))
        #expect(decoded.isPro == true)
        #expect(decoded.hasPermanentLicense == false)
        #expect(decoded.trial == .none)
    }

    @Test("EntitlementSnapshot and PaywallController distinguish isPaid from active trial")
    @MainActor
    func gateAndPaidSemantics() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(7 * 86_400)

        let activeTrial = EntitlementSnapshot(trial: .active(startedAt: start, expiresAt: end))
        #expect(activeTrial.isGateSatisfied == true)
        #expect(activeTrial.isPaid == false)

        let expiredTrial = EntitlementSnapshot(trial: .expired(endedAt: end))
        #expect(expiredTrial.isGateSatisfied == false)
        #expect(expiredTrial.isPaid == false)

        let activeController = PaywallController(
            service: MockPaywallService(),
            initialSnapshot: EntitlementSnapshot(trial: .active(startedAt: start, expiresAt: end)),
            openURL: { _ in }
        )
        #expect(activeController.isGateSatisfied == true)
        #expect(activeController.isPaid == false)

        let expiredController = PaywallController(
            service: MockPaywallService(),
            initialSnapshot: EntitlementSnapshot(trial: .expired(endedAt: end)),
            openURL: { _ in }
        )
        #expect(expiredController.isGateSatisfied == false)

        let lifetimeController = PaywallController(
            service: MockPaywallService(),
            initialSnapshot: EntitlementSnapshot(hasPermanentLicense: true, trial: .expired(endedAt: end)),
            openURL: { _ in }
        )
        #expect(lifetimeController.isPaid == true)
        #expect(lifetimeController.isGateSatisfied == true)
    }

    @Test("ResilientPaywallService expires a cached active trial once its deadline passes or clock rolls back")
    func resilientServiceExpiresCachedTrial() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(3_600)
        let clock = Mutex(start.addingTimeInterval(600))
        let kvStore = InMemoryKeyValueStore()
        kvStore.setValue(
            CachedEntitlement(
                isPro: false,
                hasPermanentLicense: false,
                trial: .active(startedAt: start, expiresAt: end),
                cachedAt: start.addingTimeInterval(600)
            ),
            for: .lastKnownEntitlement
        )

        let service = ResilientPaywallService(
            base: AlwaysFailingPaywallService(),
            store: kvStore,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )

        let active = try await service.customerInfo()
        #expect(active.trial == .active(startedAt: start, expiresAt: end))
        #expect(active.isGateSatisfied == true)

        clock.withLock { $0 = end.addingTimeInterval(1) }
        let expired = try await service.customerInfo()
        #expect(expired.trial == .expired(endedAt: end))
        #expect(expired.isGateSatisfied == false)

        kvStore.setValue(
            CachedEntitlement(
                isPro: false,
                hasPermanentLicense: false,
                trial: .active(startedAt: start, expiresAt: end),
                cachedAt: start.addingTimeInterval(-30)
            ),
            for: .lastKnownEntitlement
        )
        clock.withLock { $0 = start.addingTimeInterval(-90) }
        let rolledBack = try await service.customerInfo()
        #expect(rolledBack.trial == .expired(endedAt: end))
        #expect(rolledBack.isGateSatisfied == false)
    }

    @Test("native introductory free trial (isPro + active trial) reports isPaid == false")
    @MainActor
    func nativeIntroTrialIsNotPaid() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(7 * 86_400)
        let introTrial = TrialStatus.active(startedAt: start, expiresAt: end)

        let snapshot = EntitlementSnapshot(isPro: true, hasPermanentLicense: false, trial: introTrial)
        #expect(snapshot.isPaid == false)
        #expect(snapshot.isGateSatisfied == true)

        let controller = PaywallController(
            service: MockPaywallService(),
            initialSnapshot: snapshot,
            openURL: { _ in }
        )
        #expect(controller.isPaid == false)
        #expect(controller.isGateSatisfied == true)
    }

    @Test("TrialStatus.isActive(at:) checks active window boundaries")
    func trialStatusIsActiveAtDate() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(3_600)
        let active = TrialStatus.active(startedAt: start, expiresAt: end)

        #expect(active.isActive(at: start) == true)
        #expect(active.isActive(at: end.addingTimeInterval(-1)) == true)
        #expect(active.isActive(at: end) == false)
        #expect(active.isActive(at: end.addingTimeInterval(10)) == false)
        #expect(TrialStatus.none.isActive(at: start) == false)
        #expect(TrialStatus.expired(endedAt: end).isActive(at: start) == false)
    }
}

private struct AlwaysFailingPaywallService: PaywallService {
    private enum StubError: Error { case offline }
    func customerInfo() async throws -> EntitlementSnapshot { throw StubError.offline }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot { throw StubError.offline }
}
