//
//  AnalyticsClientTests.swift
//  AnalyticsTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import Analytics

@Suite("AnalyticsClient")
@MainActor
struct AnalyticsClientTests {
    @Test("serializes track, screenView, identify, alias, and reset in FIFO order")
    func serializesCallsInOrder() async {
        let recorder = RecordingAnalyticsService()
        let client = AnalyticsClient(service: recorder)

        client.identify(userID: "user-1", properties: ["plan": .string("pro")])
        client.screenView("Home", properties: ["tab": .int(1)])
        client.track("button_tapped", properties: ["id": .string("save")])
        client.alias(newID: "user-2", previousID: "user-1")
        client.reset()
        await client.flush()

        #expect(client.currentScreen == "Home")
        #expect(client.lastIdentifiedUserID == nil)

        let calls = await recorder.calls
        let expectedCalls: [RecordingAnalyticsService.Call] = [
            .identify(userID: "user-1", properties: ["plan": .string("pro")]),
            .track(AnalyticsEvent("screen_view", ["screen": .string("Home"), "tab": .int(1)])),
            .track(AnalyticsEvent("button_tapped", ["screen": .string("Home"), "id": .string("save")])),
            .alias(newID: "user-2", previousID: "user-1"),
            .reset,
            .flush,
        ]
        #expect(calls == expectedCalls)
    }

    @Test("syncIdentity diffs properties and emits .null for removed keys")
    func syncIdentityDiffsRemovals() async {
        let recorder = RecordingAnalyticsService()
        let client = AnalyticsClient(service: recorder)

        client.syncIdentity(
            AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro"), "beta": .bool(true)])
        )
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro")]))
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro")]))
        await client.flush()

        let identifyCalls = await recorder.identifyCalls
        let expectedIdentifyCalls: [RecordingAnalyticsService.IdentifyCall] = [
            .init(userID: "u1", properties: ["tier": .string("pro"), "beta": .bool(true)]),
            .init(userID: "u1", properties: ["tier": .string("pro"), "beta": .null]),
        ]
        #expect(identifyCalls == expectedIdentifyCalls)
    }

    @Test("screenEntered and screenExited maintain an active screen stack")
    func screenStackRestoresPreviousScreen() async {
        let recorder = RecordingAnalyticsService()
        let client = AnalyticsClient(service: recorder)

        let homeID = UUID()
        let settingsID = UUID()
        client.screenEntered(id: homeID, "Home")
        #expect(client.currentScreen == "Home")

        client.screenEntered(id: settingsID, "Settings")
        #expect(client.currentScreen == "Settings")

        client.screenExited(id: settingsID)
        #expect(client.currentScreen == "Home")

        client.screenExited(id: homeID)
        #expect(client.currentScreen == nil)

        await client.flush()
        let tracked = await recorder.trackedEvents
        #expect(tracked.map(\.name) == ["screen_view", "screen_view"])
    }

    @Test("setOptedOut persists preference, triggers callback, and rolls back if persistence fails")
    func optOutPersistenceAndRollback() async {
        let prefs = InMemoryKeyValueStore()
        prefs.setValue(true, for: KVKey<Bool>("analytics.optedOut"))

        let consentChanges = Mutex<[Bool]>([])
        let recorder = RecordingAnalyticsService()
        let client = AnalyticsClient(
            service: recorder,
            preferences: prefs,
            onConsentChange: { optedOut in
                consentChanges.withLock { $0.append(optedOut) }
            }
        )
        #expect(client.isOptedOut == true)

        // Drops tracks while opted out.
        client.track("dropped")
        #expect(client.setOptedOut(false) == true)
        #expect(prefs.value(KVKey<Bool>("analytics.optedOut")) == false)
        client.track("delivered")
        await client.flush()

        #expect(await recorder.trackedEvents == [AnalyticsEvent("delivered")])
        #expect(consentChanges.withLock { $0 } == [false])

        // If backing storage refuses the write, setOptedOut rolls back and returns false.
        let unpersistable = UnpersistableKVStore()
        let rollbackClient = AnalyticsClient(service: recorder, preferences: unpersistable, initialOptedOut: false)
        #expect(rollbackClient.setOptedOut(true) == false)
        #expect(rollbackClient.isOptedOut == false)
    }

    @Test("flush(timeout:) returns false when service hangs and cancel drops queued work")
    func flushTimeoutAndCancel() async {
        let hanging = HangingAnalyticsService()
        let hangingClient = AnalyticsClient(service: hanging)
        hangingClient.track("stalled")
        let finished = await hangingClient.flush(timeout: .milliseconds(40))
        #expect(finished == false)
        hangingClient.cancel()

        let stalling = StallingAnalyticsService()
        let client = AnalyticsClient(service: stalling)
        client.track("first")
        try? await stalling.trackStarted()
        client.track("queued")
        client.cancel()
        await stalling.release()

        #expect(await stalling.trackedEvents == [AnalyticsEvent("first")])
    }

    @Test("syncIdentity re-emits .null property deletions after cancel and ignores pre-reset confirmed properties")
    func syncIdentityPreservesRemovalsAcrossCancelAndReset() async {
        let stalling = StallingAnalyticsService()
        let client = AnalyticsClient(service: stalling)

        // 1. Confirm initial identify with tier + beta.
        client.syncIdentity(
            AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro"), "beta": .bool(true)])
        )
        await client.flush()

        // 2. Block the worker with a track call, enqueue a removal diff, then cancel before the diff executes.
        client.track("blocker")
        try? await stalling.trackStarted()
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro")]))
        client.cancel()
        await stalling.release()

        // 3. Re-syncing the reduced property bag must still emit beta: .null.
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["tier": .string("pro")]))
        await client.flush()

        let identifyCalls = await stalling.recorder.identifyCalls
        #expect(
            identifyCalls == [
                .init(userID: "u1", properties: ["tier": .string("pro"), "beta": .bool(true)]),
                .init(userID: "u1", properties: ["tier": .string("pro"), "beta": .null]),
            ]
        )

        // 4. After reset(), re-identifying u1 with fewer properties must not emit stale pre-reset .null keys.
        client.reset()
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["plan": .string("free")]))
        await client.flush()

        let afterReset = await stalling.recorder.identifyCalls
        #expect(
            afterReset.last == .init(userID: "u1", properties: ["plan": .string("free")])
        )
    }

    @Test("syncIdentity resync still emits .null for keys added by unconfirmed queued identifies")
    func syncIdentityResyncPreservesPendingAdditionRemoval() async {
        let stalling = StallingAnalyticsService()
        let client = AnalyticsClient(service: stalling)

        // Confirm baseline with only "a".
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["a": .int(1)]))
        await client.flush()

        // Stall worker, queue an identify adding "c", and overflow the identity queue so an older
        // identity call is evicted (setting needsIdentityResync) while the "c" addition stays queued.
        client.track("blocker")
        try? await stalling.trackStarted()
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["a": .int(1), "b": .int(2)]))
        client.syncIdentity(
            AnalyticsIdentity(userID: "u1", userProperties: ["a": .int(1), "b": .int(2), "c": .int(3)])
        )
        for i in 0..<ServiceCallQueue.identityCapacity - 1 {
            client.alias(newID: "alias-\(i)")
        }

        // Removing "c" before the queued addition confirms must still emit c: .null.
        client.syncIdentity(AnalyticsIdentity(userID: "u1", userProperties: ["a": .int(1), "b": .int(2)]))
        await stalling.release()
        await client.flush()

        let identifyCalls = await stalling.recorder.identifyCalls
        #expect(identifyCalls.last == .init(userID: "u1", properties: ["a": .int(1), "b": .int(2), "c": .null]))
    }
}

private final class UnpersistableKVStore: KeyValueStore, @unchecked Sendable {
    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> { .missing }
    @discardableResult func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool { false }
    @discardableResult func removeValue<Value>(for key: KVKey<Value>) -> Bool { false }
    func contains<Value>(_ key: KVKey<Value>) -> Bool { false }
}
