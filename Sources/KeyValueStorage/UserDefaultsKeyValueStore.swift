//
//  UserDefaultsKeyValueStore.swift
//  KeyValueStorage
//
//  Production `KeyValueStore` backed by `UserDefaults`.
//  Every value is JSON-encoded as `Data`.
//

public import Foundation
internal import HeirloomSupport
#if canImport(os)
public import os
#endif

/// A `KeyValueStore` backed by a `UserDefaults` suite.
///
/// All values are JSON-encoded as `Data` and read back through `Codable`.
///
/// This type intentionally does **not** conform to ``SecureKeyValueStore``:
/// `UserDefaults` is stored as a user-editable property list and included in
/// unencrypted device backups. Use `KeychainKeyValueStore` for cached
/// entitlements, trial anchors, and install identity.
///
/// ## Sendable
///
/// Marked `@unchecked Sendable` because `UserDefaults` is thread-safe for
/// concurrent reads and writes, while its `Sendable` conformance in Foundation
/// is marked unavailable.
public struct UserDefaultsKeyValueStore: KeyValueStore, @unchecked Sendable {
    let defaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let logger: KitLogger

    /// Creates a store backed by the given `UserDefaults` suite.
    public init(
        suite: UserDefaults = .standard,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        subsystem: String = "com.heirloomlogic.core",
        category: String = "kvstore"
    ) {
        self.defaults = suite
        self.encoder = encoder
        self.decoder = decoder
        self.logger = KitLogger(subsystem: subsystem, category: category)
    }

    #if canImport(os)
    /// Creates a store backed by the given `UserDefaults` suite, logging
    /// failures to the supplied `os.Logger`.
    public init(
        suite: UserDefaults = .standard,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        logger: Logger
    ) {
        self.defaults = suite
        self.encoder = encoder
        self.decoder = decoder
        self.logger = KitLogger(logger)
    }
    #endif

    /// Reads `key`, distinguishing absent keys from corrupt or undecodable payloads.
    /// Decode failures and non-`Data` payloads are logged.
    public func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        guard let raw = defaults.object(forKey: key.name) else { return .missing }
        guard let data = raw as? Data else {
            logger.error(
                "Decode failed for key '\(key.name)': stored value is not JSON Data"
            )
            return .undecodable(Data())
        }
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
    /// - Returns: `true` unless encoding failed. `UserDefaults` itself has no
    ///   reachability failure mode to report.
    @discardableResult
    public func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        guard let value else { return removeValue(for: key) }
        do {
            let data = try encoder.encode(value)
            defaults.set(data, forKey: key.name)
            return true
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
    /// - Returns: `true` — removing from a `UserDefaults` suite cannot fail.
    @discardableResult
    public func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        defaults.removeObject(forKey: key.name)
        return true
    }

    /// Returns `true` if the key has any stored value.
    public func contains<Value>(_ key: KVKey<Value>) -> Bool {
        defaults.object(forKey: key.name) != nil
    }
}
