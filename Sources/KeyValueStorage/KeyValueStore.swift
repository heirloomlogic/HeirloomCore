//
//  KeyValueStore.swift
//  KeyValueStorage
//
//  Lightweight, testable key/value persistence for scalar preferences and tokens.
//

public import Foundation
internal import HeirloomSupport
import Synchronization
#if canImport(os)
public import os
#endif

/// A type-safe key for ``KeyValueStore``.
///
/// Declare each key once on `KVKey` so the value type travels with the name:
///
/// ```swift
/// nonisolated extension KVKey where Value == Theme {
///     static let theme = KVKey<Theme>("theme")
/// }
/// ```
public struct KVKey<Value: Codable>: Sendable, Hashable {
    /// The underlying name written to the backing store.
    public let name: String

    /// Creates a key with the given backing-store name.
    public init(_ name: String) {
        self.name = name
    }
}

/// Detailed outcome of reading a key from a ``KeyValueStore``.
///
/// ``KeyValueStore/value(_:)`` collapses `.missing`, `.unreadable`, and
/// `.undecodable(_:)` to `nil`. Use ``KeyValueStore/lookup(_:)`` when the
/// caller must distinguish an absent key from a temporarily locked store
/// (for example, a locked Keychain before first unlock) or corrupt bytes.
public enum KeyValueLookupResult<Value> {
    /// Found and decoded successfully.
    case found(Value)
    /// No item exists for this key.
    case missing
    /// The item could not be read due to an environment condition such as a
    /// locked keychain or missing entitlement. Callers should not overwrite
    /// this key as if it were `.missing`.
    case unreadable
    /// An item was read, but its payload failed to decode as `Value`.
    case undecodable(Data)
}

extension KeyValueLookupResult: Sendable where Value: Sendable {}
extension KeyValueLookupResult: Equatable where Value: Equatable {}
extension KeyValueLookupResult: Hashable where Value: Hashable {}

/// A typed, `Codable`-only key/value store for scalar preferences and tokens.
public protocol KeyValueStore: Sendable {
    /// Returns the decoded value, or `nil` if the key is absent, unreadable, or
    /// its payload fails to decode as `Value`.
    func value<Value>(_ key: KVKey<Value>) -> Value?

    /// Reads `key` and reports whether a value was found, missing, unreadable,
    /// or undecodable.
    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value>

    /// Stores `value`. Passing `nil` removes the key. Encode failures are
    /// logged and trigger `assertionFailure` in DEBUG.
    ///
    /// - Returns: `true` if the store now holds the intended state.
    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool

    /// Removes the value for `key`. No-op if absent.
    ///
    /// - Returns: `true` if the key is now absent, which includes the case where
    ///   it was never present.
    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool

    /// Returns `true` if the key has any stored value, regardless of decodability.
    func contains<Value>(_ key: KVKey<Value>) -> Bool
}

extension KeyValueStore {
    /// Returns the decoded value, or `nil` if ``lookup(_:)`` returns anything
    /// other than `.found`.
    public func value<Value>(_ key: KVKey<Value>) -> Value? {
        switch lookup(key) {
        case .found(let value):
            value
        case .missing, .unreadable, .undecodable:
            nil
        }
    }
}

/// Marker protocol for tamper-resistant ``KeyValueStore`` backends suitable
/// for security-sensitive data such as cached entitlements, trial anchors, and
/// device identities.
///
/// In production Apple builds, back these APIs with `KeychainKeyValueStore`.
/// ``InMemoryKeyValueStore`` also conforms for unit tests and previews.
/// ``UserDefaultsKeyValueStore`` intentionally does not conform because
/// `UserDefaults` is a user-editable plist included in unencrypted backups.
public protocol SecureKeyValueStore: KeyValueStore {}

/// In-memory `KeyValueStore` and `SecureKeyValueStore` for tests and previews.
public final class InMemoryKeyValueStore: SecureKeyValueStore {
    private struct StorageState {
        var values: [String: Data]
        var unreadableKeys: Set<String> = []
        var allUnreadable = false
    }

    private let storage: Mutex<StorageState>
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let logger: KitLogger

    /// Creates an empty store, or one prepopulated with raw payloads.
    public init(
        _ initial: [String: Data] = [:],
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        subsystem: String = "com.heirloomlogic.core",
        category: String = "kvstore"
    ) {
        self.storage = Mutex(StorageState(values: initial))
        self.encoder = encoder
        self.decoder = decoder
        self.logger = KitLogger(subsystem: subsystem, category: category)
    }

    #if canImport(os)
    /// Creates an empty store, or one prepopulated with raw payloads, logging
    /// failures to the supplied `os.Logger`.
    public init(
        _ initial: [String: Data] = [:],
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        logger: Logger
    ) {
        self.storage = Mutex(StorageState(values: initial))
        self.encoder = encoder
        self.decoder = decoder
        self.logger = KitLogger(logger)
    }
    #endif

    /// Reads `key`, returning `.unreadable` when simulated-unreadable is active
    /// for `key.name` or the entire store.
    public func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        let lookupResult: (isUnreadable: Bool, data: Data?) = storage.withLock { state in
            if state.allUnreadable || state.unreadableKeys.contains(key.name) {
                return (true, nil)
            }
            return (false, state.values[key.name])
        }
        if lookupResult.isUnreadable { return .unreadable }
        guard let data = lookupResult.data else { return .missing }
        do {
            return .found(try decoder.decode(Value.self, from: data))
        } catch {
            logger.error(
                "Decode failed for key '\(key.name)'",
                privateDetail: error.localizedDescription
            )
            return .undecodable(data)
        }
    }

    /// Stores `value`. Passing `nil` removes the key.
    ///
    /// - Returns: `true` unless encoding failed or the key/store is marked unreadable.
    @discardableResult
    public func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        guard let value else { return removeValue(for: key) }
        do {
            let data = try encoder.encode(value)
            return storage.withLock { state in
                guard !state.allUnreadable, !state.unreadableKeys.contains(key.name) else {
                    return false
                }
                state.values[key.name] = data
                return true
            }
        } catch {
            logger.error(
                "Encode failed for key '\(key.name)'",
                privateDetail: error.localizedDescription
            )
            assertionFailure("Encode failed for key '\(key.name)': \(error)")
            return false
        }
    }

    /// Removes the value for `key`. No-op if absent.
    ///
    /// - Returns: `true` unless the key or store is currently marked unreadable.
    @discardableResult
    public func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        storage.withLock { state in
            guard !state.allUnreadable, !state.unreadableKeys.contains(key.name) else {
                return false
            }
            _ = state.values.removeValue(forKey: key.name)
            return true
        }
    }

    /// Returns `true` if the key has any stored payload and is currently readable.
    public func contains<Value>(_ key: KVKey<Value>) -> Bool {
        storage.withLock { state in
            guard !state.allUnreadable, !state.unreadableKeys.contains(key.name) else {
                return false
            }
            return state.values[key.name] != nil
        }
    }

    /// Simulates an unreadable backing store (such as a locked Keychain before
    /// first unlock) for a single key name.
    public func setUnreadable(_ unreadable: Bool, for keyName: String) {
        storage.withLock { state in
            if unreadable {
                state.unreadableKeys.insert(keyName)
            } else {
                state.unreadableKeys.remove(keyName)
            }
        }
    }

    /// Simulates an unreadable backing store (such as a locked Keychain before
    /// first unlock) for a typed ``KVKey``.
    public func setUnreadable<Value>(_ unreadable: Bool, for key: KVKey<Value>) {
        setUnreadable(unreadable, for: key.name)
    }

    /// Simulates an unreadable backing store across all keys.
    public func setAllUnreadable(_ unreadable: Bool) {
        storage.withLock { $0.allUnreadable = unreadable }
    }

    /// Returns the raw payload map. Test-only affordance.
    public func snapshot() -> [String: Data] {
        storage.withLock { $0.values }
    }

    internal enum AtomicDeviceIdentityOutcome {
        case resolved(String)
        case unreadable
        case writeFailed(String)
    }

    internal func resolveOrMintDeviceIdentity(
        for key: KVKey<String>,
        preferredCandidate: String?,
        recover: (Data) -> String?
    ) -> AtomicDeviceIdentityOutcome {
        let candidate = preferredCandidate ?? UUID().uuidString
        let outcome: (result: AtomicDeviceIdentityOutcome, encodeError: (any Error)?) = storage.withLock { state in
            guard !state.allUnreadable, !state.unreadableKeys.contains(key.name) else {
                return (.unreadable, nil)
            }
            if let existingData = state.values[key.name] {
                if let existing = try? decoder.decode(String.self, from: existingData),
                    existing.contains(where: { !$0.isWhitespace })
                {
                    return (.resolved(existing), nil)
                }
                if let recovered = recover(existingData) {
                    if let encoded = try? encoder.encode(recovered) {
                        state.values[key.name] = encoded
                    }
                    return (.resolved(recovered), nil)
                }
            }
            do {
                let encoded = try encoder.encode(candidate)
                state.values[key.name] = encoded
                return (.resolved(candidate), nil)
            } catch {
                return (.writeFailed(candidate), error)
            }
        }
        if let encodeError = outcome.encodeError {
            logger.error(
                "Encode failed for key '\(key.name)'",
                privateDetail: encodeError.localizedDescription
            )
            assertionFailure("Encode failed for key '\(key.name)': \(encodeError)")
        }
        return outcome.result
    }
}
