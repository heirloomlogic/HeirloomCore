//
//  KeyValueStoreTests.swift
//  KeyValueStorageTests
//
//  Tests for `KVKey`, `KeyValueStore`, `InMemoryKeyValueStore`, and
//  `UserDefaultsKeyValueStore`.
//

import Foundation
import Testing

@testable import KeyValueStorage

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
    fileprivate static let greeting = KVKey<String>("greeting")
}

extension KVKey where Value == Int {
    fileprivate static let answer = KVKey<Int>("answer")
}

/// Same backing-store name as `.answer` but a different value type — used to
/// verify decode-failure-returns-nil behavior.
extension KVKey where Value == String {
    fileprivate static let answerAsString = KVKey<String>("answer")
}

// MARK: - InMemoryKeyValueStore

@Suite("InMemoryKeyValueStore")
struct InMemoryKeyValueStoreTests {
    @Test("Round-trips a Codable struct")
    func roundTripStruct() {
        let store = InMemoryKeyValueStore()
        let theme = Theme(name: "dark", contrast: 80)

        store.setValue(theme, for: .theme)
        #expect(store.value(.theme) == theme)
    }

    @Test("Round-trips a Codable enum")
    func roundTripEnum() {
        let store = InMemoryKeyValueStore()
        store.setValue(SortOrder.recent, for: .sortOrder)
        #expect(store.value(.sortOrder) == .recent)
    }

    @Test("Round-trips a String payload")
    func roundTripString() {
        let store = InMemoryKeyValueStore()
        store.setValue("hello", for: .greeting)
        #expect(store.value(.greeting) == "hello")
    }

    @Test("Missing key returns nil")
    func missingKeyReturnsNil() {
        let store = InMemoryKeyValueStore()
        #expect(store.value(.greeting) == nil)
        #expect(store.contains(.greeting) == false)
    }

    @Test("setValue(nil) removes the key")
    func setNilRemoves() {
        let store = InMemoryKeyValueStore()
        store.setValue("present", for: .greeting)
        #expect(store.contains(.greeting))

        store.setValue(nil, for: .greeting)
        #expect(store.contains(.greeting) == false)
        #expect(store.value(.greeting) == nil)
    }

    @Test("removeValue removes the key")
    func removeRemoves() {
        let store = InMemoryKeyValueStore()
        store.setValue("present", for: .greeting)
        store.removeValue(for: .greeting)
        #expect(store.contains(.greeting) == false)
    }

    @Test("Decode failure on type mismatch returns nil and lookup reports undecodable")
    func decodeFailureReturnsNil() {
        let store = InMemoryKeyValueStore()
        store.setValue(42, for: .answer)
        #expect(store.value(.answerAsString) == nil)
        guard case .undecodable = store.lookup(.answerAsString) else {
            Issue.record("Expected .undecodable lookup result")
            return
        }
        #expect(store.contains(.answer))
    }

    @Test("lookup distinguishes missing, found, undecodable, and unreadable")
    func lookupReportsOutcomes() {
        let store = InMemoryKeyValueStore()
        #expect(store.lookup(.greeting) == .missing)
        store.setValue("hello", for: .greeting)
        #expect(store.lookup(.greeting) == .found("hello"))

        store.setUnreadable(true, for: .greeting)
        #expect(store.lookup(.greeting) == .unreadable)
        #expect(store.value(.greeting) == nil)
        #expect(!store.setValue("world", for: .greeting))
        store.setUnreadable(false, for: .greeting)
        #expect(store.lookup(.greeting) == .found("hello"))

        store.setAllUnreadable(true)
        #expect(store.lookup(.greeting) == .unreadable)
        store.setAllUnreadable(false)
        #expect(store.lookup(.greeting) == .found("hello"))
    }

    @Test("Concurrent writes from multiple tasks do not corrupt state")
    func concurrentWritesAreSafe() async {
        let store = InMemoryKeyValueStore()
        let count = 200

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<count {
                group.addTask {
                    store.setValue(i, for: KVKey<Int>("k\(i)"))
                }
            }
        }

        let snapshot = store.snapshot()
        #expect(snapshot.count == count)
        for i in 0..<count {
            #expect(store.value(KVKey<Int>("k\(i)")) == i)
        }
    }
}

// MARK: - UserDefaultsKeyValueStore

@Suite("UserDefaultsKeyValueStore")
struct UserDefaultsKeyValueStoreTests {
    /// Returns a fresh isolated suite + a teardown closure to remove it.
    private func makeSuite() throws -> (UserDefaults, () -> Void) {
        let name = "heirloomcore.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    @Test("Round-trips a Codable struct")
    func roundTripStruct() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        let theme = Theme(name: "dark", contrast: 80)
        store.setValue(theme, for: .theme)
        #expect(store.value(.theme) == theme)
    }

    @Test("Missing key returns nil")
    func missingKeyReturnsNil() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        #expect(store.value(.greeting) == nil)
        #expect(store.contains(.greeting) == false)
    }

    @Test("setValue(nil) removes the key")
    func setNilRemoves() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        store.setValue("present", for: .greeting)
        #expect(store.contains(.greeting))

        store.setValue(nil, for: .greeting)
        #expect(store.contains(.greeting) == false)
    }

    @Test("removeValue removes the key")
    func removeRemoves() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        store.setValue("present", for: .greeting)
        store.removeValue(for: .greeting)
        #expect(store.contains(.greeting) == false)
    }

    @Test("Decode failure on type mismatch returns nil and lookup reports undecodable")
    func decodeFailureReturnsNil() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        #expect(store.lookup(.answerAsString) == .missing)
        store.setValue(42, for: .answer)
        #expect(store.value(.answerAsString) == nil)
        guard case .undecodable = store.lookup(.answerAsString) else {
            Issue.record("Expected .undecodable lookup result")
            return
        }
        #expect(store.contains(.answer))
    }

    @Test("Malformed JSON written directly returns nil on decode")
    func malformedPayloadReturnsNil() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        defaults.set(Data([0xff, 0xfe, 0xfd]), forKey: "greeting")
        #expect(store.contains(.greeting))
        #expect(store.value(.greeting) == nil)
    }

    @Test("Non-Data values stored directly return nil while contains stays true")
    func nonDataValuesReturnNil() throws {
        let (defaults, teardown) = try makeSuite()
        defer { teardown() }
        let store = UserDefaultsKeyValueStore(suite: defaults)

        defaults.set("plain-string", forKey: "greeting")
        defaults.set(42, forKey: "answer")
        #expect(store.contains(.greeting))
        #expect(store.contains(.answer))
        #expect(store.value(.greeting) == nil)
        #expect(store.value(.answer) == nil)
    }
}
