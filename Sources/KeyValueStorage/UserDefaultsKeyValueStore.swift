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
/// ## Wire Format
///
/// Each value written through ``setValue(_:for:)`` is encoded directly with
/// `encoder` (default: `JSONEncoder()`) and stored as raw `Data` under
/// ``KVKey/name`` via `UserDefaults.set(_:forKey:)`, with no wrapper object or
/// envelope. Removing a value calls `UserDefaults.removeObject(forKey:)`.
///
/// This raw JSON `Data` format is stable so lightweight extensions (such as
/// WidgetKit, Watch, or App Intents targets) that skip linking
/// `KeyValueStorage` can read the shared App Group `UserDefaults` suite with
/// `UserDefaults.data(forKey:)` and decode payloads directly with a matching
/// `JSONDecoder`.
///
/// ## Security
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

    /// Creates a store backed by the platform-resolved App Group `UserDefaults`
    /// suite, returning `nil` if the suite cannot be opened.
    ///
    /// Callers can fall back to `UserDefaultsKeyValueStore()` (`.standard`)
    /// when this initializer returns `nil`.
    ///
    /// - Parameters:
    ///   - appGroupIdentifier: The base App Group identifier (for example
    ///     `"group.com.example.app"`).
    ///   - teamIdentifier: The Apple Developer Team ID (for example
    ///     `"TEAMID1234"` or `"TEAMID1234."`).
    ///   - format: Suite naming format. Defaults to
    ///     ``AppGroupDefaults/SuiteFormat/current``.
    ///   - encoder: JSON encoder used to serialize values.
    ///   - decoder: JSON decoder used to deserialize values.
    ///   - subsystem: Logging subsystem for failure diagnostics.
    ///   - category: Logging category for failure diagnostics.
    public init?(
        appGroupIdentifier: String,
        teamIdentifier: String,
        format: AppGroupDefaults.SuiteFormat = .current,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        subsystem: String = "com.heirloomlogic.core",
        category: String = "kvstore"
    ) {
        guard
            let suite = AppGroupDefaults.userDefaults(
                groupIdentifier: appGroupIdentifier,
                teamIdentifier: teamIdentifier,
                format: format
            )
        else {
            return nil
        }
        self.init(
            suite: suite,
            encoder: encoder,
            decoder: decoder,
            subsystem: subsystem,
            category: category
        )
    }

    #if canImport(os)
    /// Creates a store backed by the platform-resolved App Group `UserDefaults`
    /// suite, logging failures to the supplied `os.Logger` and returning `nil`
    /// if the suite cannot be opened.
    ///
    /// - Parameters:
    ///   - appGroupIdentifier: The base App Group identifier (for example
    ///     `"group.com.example.app"`).
    ///   - teamIdentifier: The Apple Developer Team ID (for example
    ///     `"TEAMID1234"` or `"TEAMID1234."`).
    ///   - format: Suite naming format. Defaults to
    ///     ``AppGroupDefaults/SuiteFormat/current``.
    ///   - encoder: JSON encoder used to serialize values.
    ///   - decoder: JSON decoder used to deserialize values.
    ///   - logger: `os.Logger` used for failure logging.
    public init?(
        appGroupIdentifier: String,
        teamIdentifier: String,
        format: AppGroupDefaults.SuiteFormat = .current,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        logger: Logger
    ) {
        guard
            let suite = AppGroupDefaults.userDefaults(
                groupIdentifier: appGroupIdentifier,
                teamIdentifier: teamIdentifier,
                format: format
            )
        else {
            return nil
        }
        self.init(
            suite: suite,
            encoder: encoder,
            decoder: decoder,
            logger: logger
        )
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

    /// Copies raw `Data` values from `source` into this store's backing
    /// `UserDefaults` suite for each key in `keys` that is not already present.
    ///
    /// Existing destination objects are never overwritten and `source` is left
    /// unmodified, so running this on every launch is idempotent.
    ///
    /// - Parameters:
    ///   - source: The `UserDefaults` suite to seed missing values from
    ///     (typically `.standard`).
    ///   - keys: The key names to inspect and copy when missing in this store.
    /// - Returns: The keys whose raw `Data` values were newly copied, in input
    ///   order without duplicates.
    @discardableResult
    public func seedMissingValues(from source: UserDefaults, keys: [String]) -> [String] {
        defaults.seedMissingValues(from: source, keys: keys)
    }
}
