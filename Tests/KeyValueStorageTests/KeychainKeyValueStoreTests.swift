//
//  KeychainKeyValueStoreTests.swift
//  KeyValueStorageTests
//

#if canImport(Security)
import Foundation
import Security
import Testing

@testable import KeyValueStorage

/// Deletes every Keychain item scoped to `service`.
private func wipe(service: String) {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecUseDataProtectionKeychain as String: true,
    ]
    _ = SecItemDelete(query as CFDictionary)
}

/// Probes the data-protection keychain by adding and deleting a single item.
private func isKeychainAvailable() -> Bool {
    let service = "heirloomcore.probe.\(UUID().uuidString)"
    let addQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: "probe",
        kSecValueData as String: Data([0x00]),
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecUseDataProtectionKeychain as String: true,
    ]
    let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
    guard addStatus == errSecSuccess else { return false }
    wipe(service: service)
    return true
}

// MARK: - Fixtures

private struct Theme: Codable, Equatable, Sendable {
    var name: String
    var contrast: Int
}

private enum SortOrder: String, Codable, Equatable, Sendable {
    case alphabetical
    case recent
}

extension KVKey where Value == Theme {
    fileprivate static let theme = KVKey<Theme>("theme")
}

extension KVKey where Value == SortOrder {
    fileprivate static let sortOrder = KVKey<SortOrder>("sortOrder")
}

extension KVKey where Value == String {
    fileprivate static let deviceID = KVKey<String>("device-id")
}

extension KVKey where Value == Int {
    fileprivate static let counter = KVKey<Int>("counter")
}

extension KVKey where Value == String {
    fileprivate static let counterAsString = KVKey<String>("counter")
}

// MARK: - Suite

@Suite(
    "KeychainKeyValueStore",
    .enabled(
        if: isKeychainAvailable(),
        "Keychain not accessible — `swift test` on macOS lacks the keychain entitlement. Run in Xcode or on iOS simulator."
    )
)
struct KeychainKeyValueStoreTests {
    private func makeStore() -> (KeychainKeyValueStore, () -> Void) {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        return (KeychainKeyValueStore(service: service), { wipe(service: service) })
    }

    @Test("Round-trips a Codable struct")
    func roundTripStruct() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        let theme = Theme(name: "dark", contrast: 80)
        store.setValue(theme, for: .theme)
        #expect(store.value(.theme) == theme)
    }

    @Test("Round-trips a Codable enum")
    func roundTripEnum() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.setValue(SortOrder.recent, for: .sortOrder)
        #expect(store.value(.sortOrder) == .recent)
    }

    @Test("Round-trips a String payload")
    func roundTripString() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        let id = UUID().uuidString
        store.setValue(id, for: .deviceID)
        #expect(store.value(.deviceID) == id)
    }

    @Test("Missing key returns nil")
    func missingKeyReturnsNil() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        #expect(store.value(.deviceID) == nil)
        #expect(store.contains(.deviceID) == false)
    }

    @Test("setValue(nil) removes the key")
    func setNilRemoves() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.setValue("present", for: .deviceID)
        #expect(store.contains(.deviceID))

        store.setValue(nil, for: .deviceID)
        #expect(store.contains(.deviceID) == false)
        #expect(store.value(.deviceID) == nil)
    }

    @Test("removeValue removes the key")
    func removeRemoves() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.setValue("present", for: .deviceID)
        store.removeValue(for: .deviceID)
        #expect(store.contains(.deviceID) == false)
    }

    @Test("removeValue on a missing key is a no-op")
    func removeMissingIsNoOp() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.removeValue(for: .deviceID)
        #expect(store.contains(.deviceID) == false)
    }

    @Test("Decode failure on type mismatch returns nil")
    func decodeFailureReturnsNil() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.setValue(42, for: .counter)
        #expect(store.value(.counterAsString) == nil)
        #expect(store.contains(.counter))
    }

    @Test("setValue twice updates the existing item")
    func updateOverwrites() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        store.setValue("first", for: .deviceID)
        store.setValue("second", for: .deviceID)
        #expect(store.value(.deviceID) == "second")
    }

    @Test("Items in different services do not collide")
    func servicesAreIsolated() {
        let (storeA, teardownA) = makeStore()
        let (storeB, teardownB) = makeStore()
        defer {
            teardownA()
            teardownB()
        }

        storeA.setValue("a-value", for: .deviceID)
        storeB.setValue("b-value", for: .deviceID)

        #expect(storeA.value(.deviceID) == "a-value")
        #expect(storeB.value(.deviceID) == "b-value")
    }

    @Test("Value survives across store instances with the same service")
    func valueSurvivesAcrossInstances() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        defer { wipe(service: service) }

        let writer = KeychainKeyValueStore(service: service)
        let id = UUID().uuidString
        writer.setValue(id, for: .deviceID)

        let reader = KeychainKeyValueStore(service: service)
        #expect(reader.value(.deviceID) == id)
    }

    @Test("Device-ID hydration pattern: read-or-mint round-trips")
    func deviceIDHydrationPattern() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        let firstLaunchID =
            store.value(.deviceID)
            ?? {
                let new = UUID().uuidString
                store.setValue(new, for: .deviceID)
                return new
            }()

        let secondLaunchID =
            store.value(.deviceID)
            ?? {
                let new = UUID().uuidString
                store.setValue(new, for: .deviceID)
                return new
            }()

        #expect(firstLaunchID == secondLaunchID)
    }

    @Test("Successful writes and removals report true")
    func successfulMutationsReportTrue() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        #expect(store.setValue("present", for: .deviceID))
        #expect(store.setValue("updated", for: .deviceID))
        #expect(store.removeValue(for: .deviceID))
    }

    @Test("Removing an absent key reports true — the key is absent either way")
    func removingAbsentKeyReportsTrue() {
        let (store, teardown) = makeStore()
        defer { teardown() }

        #expect(store.removeValue(for: .deviceID))
        #expect(store.setValue(nil, for: .deviceID))
    }

    @Test("deviceIdentity recovers a raw UTF-8 identity and migrates it to the JSON encoding")
    func deviceIdentityRecoversRawUTF8Identity() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        defer { wipe(service: service) }

        let original = UUID().uuidString
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: KVKey<String>.deviceID.name,
            kSecValueData as String: Data(original.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecUseDataProtectionKeychain as String: true,
        ]
        #expect(SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)

        let store: any KeyValueStore = KeychainKeyValueStore(service: service)
        #expect(store.deviceIdentity() == original)
        #expect(store.value(.deviceID) == original)
    }

    @Test("deviceIdentity overwrites an item that's undecodable and unrecoverable")
    func deviceIdentityOverwritesUnrecoverableGarbage() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        defer { wipe(service: service) }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: KVKey<String>.deviceID.name,
            kSecValueData as String: Data("not-an-identity".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecUseDataProtectionKeychain as String: true,
        ]
        #expect(SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)

        let store: any KeyValueStore = KeychainKeyValueStore(service: service)
        let minted = store.deviceIdentity()
        #expect(UUID(uuidString: minted) != nil)
        #expect(store.value(.deviceID) == minted)
    }
}

// MARK: - Failure classification

@Suite("KeychainKeyValueStore failure classification")
struct KeychainFailureClassificationTests {
    @Test(
        "Environment-determined statuses are not programmer errors",
        arguments: [
            errSecMissingEntitlement,
            errSecInteractionNotAllowed,
            errSecNotAvailable,
            errSecAuthFailed,
        ] as [OSStatus]
    )
    func environmentStatuses(status: OSStatus) {
        #expect(KeychainKeyValueStore.failureKind(for: status) == .environment)
    }

    @Test(
        "Malformed-query and unknown statuses stay programmer errors",
        arguments: [
            errSecParam,
            errSecAllocate,
            errSecBadReq,
            errSecDuplicateItem,
            errSecItemNotFound,
            errSecDecode,
            OSStatus(-99_999),
        ] as [OSStatus]
    )
    func programmerErrorStatuses(status: OSStatus) {
        #expect(KeychainKeyValueStore.failureKind(for: status) == .programmerError)
    }
}

// MARK: - Unentitled host

@Suite(
    "KeychainKeyValueStore on an unentitled host",
    .enabled(
        if: !isKeychainAvailable(),
        "Keychain is available here — this suite covers the unentitled path only."
    )
)
struct KeychainUnentitledHostTests {
    private func makeStore() -> KeychainKeyValueStore {
        KeychainKeyValueStore(service: "heirloomcore.tests.\(UUID().uuidString)")
    }

    @Test("setValue degrades instead of trapping, and reports the failure")
    func setValueDegrades() {
        #expect(makeStore().setValue("value", for: .deviceID) == false)
    }

    @Test("A failed write leaves the key absent rather than half-written")
    func failedWriteLeavesKeyAbsent() {
        let store = makeStore()
        _ = store.setValue("value", for: .deviceID)

        #expect(store.value(.deviceID) == nil)
        #expect(store.contains(.deviceID) == false)
    }

    @Test("deviceIdentity returns a usable identity instead of crashing")
    func deviceIdentityDegrades() {
        let identity = makeStore().deviceIdentity()

        #expect(UUID(uuidString: identity) != nil)
    }

    @Test("removeValue on an unentitled host is still a no-op, not a trap")
    func removeValueDegrades() {
        let store = makeStore()
        _ = store.removeValue(for: .deviceID)

        #expect(store.contains(.deviceID) == false)
    }

    @Test("deviceIdentity memoizes a session identity per store location when writes fail")
    func deviceIdentityMemoizesSessionIdentityWhenWriteFails() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        let otherService = "heirloomcore.tests.\(UUID().uuidString)"
        let first = KeychainKeyValueStore(service: service).deviceIdentity()
        let second = KeychainKeyValueStore(service: service).deviceIdentity()
        let other = KeychainKeyValueStore(service: otherService).deviceIdentity()

        #expect(first == second)
        #expect(first != other)
    }
}

// MARK: - Session identity memoization

@Suite("KeychainKeyValueStore session identity memoization")
struct SessionIdentityTests {
    @Test("agrees across separate store instances at the same location")
    func agreesAcrossInstances() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        let first = KeychainKeyValueStore(service: service).sessionIdentity(for: .deviceID)
        let second = KeychainKeyValueStore(service: service).sessionIdentity(for: .deviceID)

        #expect(first == second)
    }

    @Test("differs across different store locations")
    func differsAcrossLocations() {
        let first = KeychainKeyValueStore(service: "heirloomcore.tests.\(UUID().uuidString)")
            .sessionIdentity(for: .deviceID)
        let second = KeychainKeyValueStore(service: "heirloomcore.tests.\(UUID().uuidString)")
            .sessionIdentity(for: .deviceID)

        #expect(first != second)
    }

    @Test("differs across different keys at the same location")
    func differsAcrossKeys() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        let store = KeychainKeyValueStore(service: service)
        let other = KVKey<String>("other-key")

        #expect(store.sessionIdentity(for: .deviceID) != store.sessionIdentity(for: other))
    }

    @Test("is a valid UUID string")
    func isAValidUUID() {
        let identity = KeychainKeyValueStore(service: "heirloomcore.tests.\(UUID().uuidString)")
            .sessionIdentity(for: .deviceID)

        #expect(UUID(uuidString: identity) != nil)
    }

    @Test("delimiter characters in service, accessGroup, and key never collide")
    func delimiterCollisionPrevented() {
        let prefix = "heirloomcore.tests.\(UUID().uuidString)"
        let a = KeychainKeyValueStore(service: "\(prefix)|b", accessGroup: nil)
            .sessionIdentity(for: KVKey<String>("c"))
        let b = KeychainKeyValueStore(service: prefix, accessGroup: "b")
            .sessionIdentity(for: KVKey<String>("c"))
        let c = KeychainKeyValueStore(service: prefix, accessGroup: nil)
            .sessionIdentity(for: KVKey<String>("b|c"))
        let d = KeychainKeyValueStore(service: prefix, accessGroup: "")
            .sessionIdentity(for: KVKey<String>("c"))
        let e = KeychainKeyValueStore(service: prefix, accessGroup: nil)
            .sessionIdentity(for: KVKey<String>("c"))

        #expect(Set([a, b, c, d, e]).count == 5)
    }

    @Test("agrees across instances sharing both service and accessGroup")
    func agreesWithAccessGroup() {
        let service = "heirloomcore.tests.\(UUID().uuidString)"
        let first = KeychainKeyValueStore(service: service, accessGroup: "group.app")
            .sessionIdentity(for: .deviceID)
        let second = KeychainKeyValueStore(service: service, accessGroup: "group.app")
            .sessionIdentity(for: .deviceID)

        #expect(first == second)
    }
}

// MARK: - Write retry

@Suite("KeychainKeyValueStore write retry")
struct KeychainWriteRetryTests {
    @Test("retries after errSecDuplicateItem followed by errSecItemNotFound and succeeds on add")
    func retriesAndSucceedsOnAdd() {
        var addResults: [OSStatus] = [errSecDuplicateItem, errSecSuccess]
        var updateResults: [OSStatus] = [errSecItemNotFound]
        var addCalls = 0
        var updateCalls = 0

        let result = KeychainKeyValueStore.writeWithRetry {
            addCalls += 1
            return addResults.removeFirst()
        } update: {
            updateCalls += 1
            return updateResults.removeFirst()
        }

        #expect(result.status == errSecSuccess)
        #expect(addCalls == 2)
        #expect(updateCalls == 1)
    }

    @Test("retries after errSecDuplicateItem followed by errSecItemNotFound and succeeds on update")
    func retriesAndSucceedsOnUpdate() {
        var addResults: [OSStatus] = [errSecDuplicateItem, errSecDuplicateItem]
        var updateResults: [OSStatus] = [errSecItemNotFound, errSecSuccess]
        var addCalls = 0
        var updateCalls = 0

        let result = KeychainKeyValueStore.writeWithRetry {
            addCalls += 1
            return addResults.removeFirst()
        } update: {
            updateCalls += 1
            return updateResults.removeFirst()
        }

        #expect(result.status == errSecSuccess)
        #expect(addCalls == 2)
        #expect(updateCalls == 2)
    }

    @Test("stops after maxAttempts when TOCTOU race persists")
    func stopsAtMaxAttempts() {
        var addCalls = 0
        var updateCalls = 0

        let result = KeychainKeyValueStore.writeWithRetry(maxAttempts: 3) {
            addCalls += 1
            return errSecDuplicateItem
        } update: {
            updateCalls += 1
            return errSecItemNotFound
        }

        #expect(result.operation == "Keychain update failed")
        #expect(result.status == errSecItemNotFound)
        #expect(addCalls == 3)
        #expect(updateCalls == 3)
    }

    @Test("non-missing update error does not retry")
    func otherUpdateErrorDoesNotRetry() {
        var addCalls = 0
        var updateCalls = 0

        let result = KeychainKeyValueStore.writeWithRetry {
            addCalls += 1
            return errSecDuplicateItem
        } update: {
            updateCalls += 1
            return errSecParam
        }

        #expect(result.operation == "Keychain update failed")
        #expect(result.status == errSecParam)
        #expect(addCalls == 1)
        #expect(updateCalls == 1)
    }

    @Test("non-duplicate add error fails immediately without calling update")
    func otherAddErrorSkipsUpdate() {
        var updateCalls = 0

        let result = KeychainKeyValueStore.writeWithRetry {
            errSecMissingEntitlement
        } update: {
            updateCalls += 1
            return errSecSuccess
        }

        #expect(result.operation == "Keychain add failed")
        #expect(result.status == errSecMissingEntitlement)
        #expect(updateCalls == 0)
    }

    @Test("classifyAddIfAbsent distinguishes added, duplicate, and failure statuses")
    func classifyAddIfAbsentOutcomes() {
        #expect(KeychainKeyValueStore.classifyAddIfAbsent(errSecSuccess) == .added)
        #expect(KeychainKeyValueStore.classifyAddIfAbsent(errSecDuplicateItem) == .alreadyExists)
        #expect(KeychainKeyValueStore.classifyAddIfAbsent(errSecMissingEntitlement) == .failed)
        #expect(KeychainKeyValueStore.classifyAddIfAbsent(errSecInteractionNotAllowed) == .failed)
    }
}

// MARK: - Identity recovery

@Suite("KeychainKeyValueStore.recoverIdentity(fromUndecodable:)")
struct RecoverIdentityTests {
    @Test("recovers a raw UTF-8 UUID string")
    func recoversRawUUID() {
        let uuid = UUID()
        #expect(KeychainKeyValueStore.recoverIdentity(fromUndecodable: Data(uuid.uuidString.utf8)) == uuid.uuidString)
    }

    @Test("recovers a UUID string with surrounding whitespace")
    func recoversTrimmedUUID() {
        let uuid = UUID()
        let padded = Data("  \(uuid.uuidString)\n".utf8)
        #expect(KeychainKeyValueStore.recoverIdentity(fromUndecodable: padded) == uuid.uuidString)
    }

    @Test(
        "rejects text that isn't a UUID",
        arguments: ["not-a-uuid", "", "   ", "12345", "550e8400-e29b-41d4-a716"]
    )
    func rejectsNonUUIDText(_ text: String) {
        #expect(KeychainKeyValueStore.recoverIdentity(fromUndecodable: Data(text.utf8)) == nil)
    }

    @Test("rejects a JSON-quoted string")
    func rejectsQuotedJSON() {
        let uuid = UUID()
        let quoted = Data("\"\(uuid.uuidString)\"".utf8)
        #expect(KeychainKeyValueStore.recoverIdentity(fromUndecodable: quoted) == nil)
    }

    @Test("rejects bytes that aren't valid UTF-8")
    func rejectsInvalidUTF8() {
        let invalid = Data([0xFF, 0xFE, 0xFD])
        #expect(KeychainKeyValueStore.recoverIdentity(fromUndecodable: invalid) == nil)
    }
}
#endif
