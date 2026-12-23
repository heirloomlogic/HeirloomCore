//
//  DeviceIdentityTests.swift
//  KeyValueStorageTests
//
//  Tests for `KeyValueStore.deviceIdentity()` — read-or-mint of a stable
//  per-install identity.
//

import Foundation
import Testing

@testable import KeyValueStorage

@Suite("KeyValueStore.deviceIdentity", .serialized)
struct DeviceIdentityTests {
    @Test("mints and persists a UUID on first call")
    func mintsOnFirstCall() {
        let store = InMemoryKeyValueStore()
        #expect(store.value(.deviceID) == nil)

        let id = store.deviceIdentity()

        #expect(UUID(uuidString: id) != nil)
        #expect(store.value(.deviceID) == id)
    }

    @Test("returns the same identity on subsequent calls")
    func stableAcrossCalls() {
        let store = InMemoryKeyValueStore()
        let first = store.deviceIdentity()
        let second = store.deviceIdentity()
        #expect(first == second)
    }

    @Test("a store that already holds an identity returns it unchanged")
    func survivesAcrossStoreInstances() {
        let backing = InMemoryKeyValueStore()
        let original = backing.deviceIdentity()

        let relaunched = InMemoryKeyValueStore(backing.snapshot())
        #expect(relaunched.deviceIdentity() == original)
    }

    @Test("honors a custom key")
    func customKey() {
        let store = InMemoryKeyValueStore()
        let custom = KVKey<String>("my.device.id")
        let id = store.deviceIdentity(key: custom)
        #expect(store.value(custom) == id)
        #expect(store.value(.deviceID) == nil)
    }

    @Test("the persisted value is authoritative when a concurrent racer wins")
    func persistedValueIsAuthoritative() {
        let store = RacingKeyValueStore(winner: "racer-id")
        let id = store.deviceIdentity()
        #expect(id == "racer-id")
    }

    @Test("a store that cannot persist still yields a usable identity")
    func unpersistableStoreStillMints() {
        let store = UnpersistableKeyValueStore()

        #expect(UUID(uuidString: store.deviceIdentity()) != nil)
    }

    @Test("a failed write skips the read-back it can only lose")
    func failedWriteSkipsReadBack() {
        let store = UnpersistableKeyValueStore()

        _ = store.deviceIdentity()

        #expect(store.readCount == 1)
    }

    @Test("unreadable store uses memoized session identity without overwriting stored value")
    func unreadableStorePreservesExistingItem() {
        let store = InMemoryKeyValueStore()
        store.setValue("persisted-id", for: .deviceID)
        store.setUnreadable(true, for: .deviceID)

        let sessionFirst = store.deviceIdentity()
        let sessionSecond = store.deviceIdentity()
        #expect(UUID(uuidString: sessionFirst) != nil)
        #expect(sessionFirst == sessionSecond)

        store.setUnreadable(false, for: .deviceID)
        #expect(store.deviceIdentity() == "persisted-id")
    }

    @Test("deallocated reference-type unreadable stores are pruned from session identity cache")
    func deallocatedUnreadableObjectStoresDoNotLeakCacheEntries() {
        do {
            let store = InMemoryKeyValueStore()
            store.setUnreadable(true, for: .deviceID)
            _ = store.deviceIdentity()
        }
        let liveStore = InMemoryKeyValueStore()
        liveStore.setUnreadable(true, for: .deviceID)
        let first = liveStore.deviceIdentity()
        let second = liveStore.deviceIdentity()
        #expect(first == second)
        #expect(DeviceIdentitySessionCache.retainedObjectEntryCount == 1)
    }

    @Test("failed write returns a consistent session-cached identity across calls")
    func unpersistableStoreReturnsStableSessionIdentity() {
        let store = UnpersistableKeyValueStore()

        let first = store.deviceIdentity()
        let second = store.deviceIdentity()

        #expect(UUID(uuidString: first) != nil)
        #expect(first == second)
        #expect(store.readCount == 2)
    }

    @Test("deinit calling deviceIdentity during cache pruning does not deadlock")
    func deinitCallingDeviceIdentityDoesNotDeadlockDuringPruning() async {
        let companion = InMemoryKeyValueStore()
        companion.setUnreadable(true, for: .deviceID)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                let target = DeinitReentrantKeyValueStore {
                    _ = companion.deviceIdentity()
                }
                _ = target.deviceIdentity()
                group.addTask {
                    _ = companion.deviceIdentity()
                    _ = target.contains(.deviceID)
                }
            }
        }
        #expect(UUID(uuidString: companion.deviceIdentity()) != nil)
    }

    @Test("rejects empty or whitespace-only persisted device IDs and mints a fresh UUID")
    func rejectsEmptyAndWhitespacePersistedIdentity() {
        for blank in ["", "   \n\t "] {
            let store = InMemoryKeyValueStore()
            store.setValue(blank, for: .deviceID)
            let id = store.deviceIdentity()
            #expect(UUID(uuidString: id) != nil)
            #expect(store.value(.deviceID) == id)
        }
    }

    @Test("distinct UserDefaults suites do not share cached session device identity")
    func distinctUserDefaultsSuitesIsolateSessionCache() throws {
        let suiteA = "heirloomcore.test.identity.\(UUID().uuidString)"
        let suiteB = "heirloomcore.test.identity.\(UUID().uuidString)"
        let defaultsA = try #require(UserDefaults(suiteName: suiteA))
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let kvA1 = UserDefaultsKeyValueStore(suite: defaultsA)
        let kvA2 = UserDefaultsKeyValueStore(suite: defaultsA)
        let kvB = UserDefaultsKeyValueStore(suite: defaultsB)

        let cachedA1 = DeviceIdentitySessionCache.identity(for: kvA1, key: .deviceID)
        let cachedA2 = DeviceIdentitySessionCache.identity(for: kvA2, key: .deviceID)
        let cachedB = DeviceIdentitySessionCache.identity(for: kvB, key: .deviceID)
        #expect(cachedA1 == cachedA2)
        #expect(cachedA1 != cachedB)

        let idA = kvA1.deviceIdentity()
        let idB = kvB.deviceIdentity()
        #expect(idA != idB)
        #expect(kvA1.deviceIdentity() == idA)
        #expect(kvB.deviceIdentity() == idB)
    }

    @Test("deallocated UserDefaults instances are pruned from session identity cache")
    func deallocatedUserDefaultsDoNotLeakCacheEntries() {
        final class EphemeralUserDefaults: UserDefaults {}

        weak var weakDefaults: EphemeralUserDefaults?
        var firstMinted: String?
        do {
            let defaults = EphemeralUserDefaults()
            weakDefaults = defaults
            let store = UserDefaultsKeyValueStore(suite: defaults)
            firstMinted = DeviceIdentitySessionCache.identity(for: store, key: .deviceID)
            #expect(DeviceIdentitySessionCache.identity(for: store, key: .deviceID) == firstMinted)
        }
        #expect(weakDefaults == nil, "premise: ephemeral UserDefaults released")

        let liveStore = InMemoryKeyValueStore()
        _ = DeviceIdentitySessionCache.identity(for: liveStore, key: .deviceID)
        #expect(DeviceIdentitySessionCache.retainedObjectEntryCount == 1)
    }

    @Test("concurrent first-launch deviceIdentity calls mint and persist a single UUID")
    func concurrentFirstLaunchMintIsAtomic() async throws {
        let memory = InMemoryKeyValueStore()
        let memoryResults = await withTaskGroup(of: String.self, returning: Set<String>.self) { group in
            for _ in 0..<50 {
                group.addTask { memory.deviceIdentity() }
            }
            var seen: Set<String> = []
            for await id in group {
                seen.insert(id)
            }
            return seen
        }
        #expect(memoryResults.count == 1)
        let memoryID = try #require(memoryResults.first)
        #expect(UUID(uuidString: memoryID) != nil)
        #expect(memory.value(.deviceID) == memoryID)

        let suiteName = "heirloomcore.test.identity.atomic.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let defaultsStore = UserDefaultsKeyValueStore(suite: defaults)
        let defaultsResults = await withTaskGroup(of: String.self, returning: Set<String>.self) { group in
            for _ in 0..<50 {
                group.addTask { defaultsStore.deviceIdentity() }
            }
            var seen: Set<String> = []
            for await id in group {
                seen.insert(id)
            }
            return seen
        }
        #expect(defaultsResults.count == 1)
        let defaultsID = try #require(defaultsResults.first)
        #expect(UUID(uuidString: defaultsID) != nil)
        #expect(defaultsStore.value(.deviceID) == defaultsID)
    }

    @Test("unreadable store transitioning to missing persists the previously cached session UUID")
    func unreadableToMissingPersistsSessionUUID() {
        let store = InMemoryKeyValueStore()
        store.setUnreadable(true, for: .deviceID)

        let sessionID = store.deviceIdentity()
        #expect(UUID(uuidString: sessionID) != nil)

        store.setUnreadable(false, for: .deviceID)
        let unlockedID = store.deviceIdentity()
        #expect(unlockedID == sessionID)
        #expect(store.value(.deviceID) == sessionID)

        // Removing the persisted ID afterward must mint a fresh UUID rather than resurrecting sessionID.
        #expect(store.removeValue(for: .deviceID) == true)
        let rotatedID = store.deviceIdentity()
        #expect(UUID(uuidString: rotatedID) != nil)
        #expect(rotatedID != sessionID)
        #expect(store.value(.deviceID) == rotatedID)
    }

    @Test("resolving a pre-existing ID clears the locked-boot session UUID so later removal rotates cleanly")
    func resolvingExistingIdentityClearsSessionCache() {
        let store = InMemoryKeyValueStore()
        store.setValue("persisted-id", for: .deviceID)
        store.setUnreadable(true, for: .deviceID)

        let tempSessionID = store.deviceIdentity()
        #expect(tempSessionID != "persisted-id")

        store.setUnreadable(false, for: .deviceID)
        #expect(store.deviceIdentity() == "persisted-id")

        #expect(store.removeValue(for: .deviceID) == true)
        let rotatedID = store.deviceIdentity()
        #expect(UUID(uuidString: rotatedID) != nil)
        #expect(rotatedID != tempSessionID)
        #expect(rotatedID != "persisted-id")
    }
}

private final class RacingKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let winner: String
    private var hasWritten = false

    init(winner: String) {
        self.winner = winner
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        guard hasWritten, let value = winner as? Value else { return .missing }
        return .found(value)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        hasWritten = true
        return true
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        hasWritten = false
        return true
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        hasWritten
    }
}

private final class UnpersistableKeyValueStore: KeyValueStore, @unchecked Sendable {
    private(set) var readCount = 0

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        readCount += 1
        return .missing
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool { false }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool { false }

    func contains<Value>(_ key: KVKey<Value>) -> Bool { false }
}

private final class DeinitReentrantKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let onDeinit: @Sendable () -> Void

    init(onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit()
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> { .unreadable }
    @discardableResult func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool { false }
    @discardableResult func removeValue<Value>(for key: KVKey<Value>) -> Bool { false }
    func contains<Value>(_ key: KVKey<Value>) -> Bool { false }
}
