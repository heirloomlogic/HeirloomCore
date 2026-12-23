//
//  KeychainKeyValueStore.swift
//  KeyValueStorage
//
//  `KeyValueStore` backed by the system Keychain on Apple platforms.
//  Every value is JSON-encoded as `Data` and stored as a generic password
//  item keyed by `(service, account)` where `account = key.name`.
//

#if canImport(Security)
public import Foundation
import Security
public import os

/// A `KeyValueStore` backed by the system Keychain.
///
/// Values are JSON-encoded as `Data` and stored as `kSecClassGenericPassword`
/// items keyed by `(service, account)` where `service` is supplied at init
/// and `account` is ``KVKey/name``.
public struct KeychainKeyValueStore: SecureKeyValueStore, Sendable {
    /// Controls when stored items are readable. See Apple's
    /// `kSecAttrAccessible` documentation for the full semantics.
    public enum Accessibility: Sendable, Equatable, Hashable, CaseIterable {
        /// Accessible after first unlock. Migrates via an encrypted device
        /// backup. This store never sets `kSecAttrSynchronizable`, so items
        /// never sync through iCloud Keychain regardless of accessibility.
        case afterFirstUnlock
        /// Accessible after first unlock. **This device only** — excluded
        /// from encrypted-backup migration too. Default.
        case afterFirstUnlockThisDeviceOnly
        /// Accessible only while the device is unlocked. Migrates via an
        /// encrypted device backup; see ``afterFirstUnlock`` on iCloud sync.
        case whenUnlocked
        /// Accessible only while the device is unlocked. This device only.
        case whenUnlockedThisDeviceOnly
        /// Requires a passcode to be set on the device; deleted if the
        /// passcode is removed. Strictest level commonly used.
        case whenPasscodeSetThisDeviceOnly

        fileprivate var rawValue: CFString {
            switch self {
            case .afterFirstUnlock:
                return kSecAttrAccessibleAfterFirstUnlock
            case .afterFirstUnlockThisDeviceOnly:
                return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenUnlocked:
                return kSecAttrAccessibleWhenUnlocked
            case .whenUnlockedThisDeviceOnly:
                return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .whenPasscodeSetThisDeviceOnly:
                return kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            }
        }
    }

    private let service: String
    private let accessGroup: String?
    private let accessibility: Accessibility
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let logger: Logger

    /// Creates a Keychain-backed store.
    ///
    /// - Parameters:
    ///   - service: The `kSecAttrService` value used to scope this store's
    ///     items. Typically the app's bundle identifier or a stable
    ///     reverse-DNS string.
    ///   - accessGroup: Optional `kSecAttrAccessGroup`. Set to share items
    ///     across apps or extensions in the same Keychain access group.
    ///   - accessibility: When items become readable. See ``Accessibility``.
    ///   - encoder: JSON encoder used to serialize values.
    ///   - decoder: JSON decoder used to deserialize values.
    ///   - logger: `os.Logger` used for failure logging.
    public init(
        service: String,
        accessGroup: String? = nil,
        accessibility: Accessibility = .afterFirstUnlockThisDeviceOnly,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        logger: Logger = Logger(subsystem: "com.heirloomlogic.core", category: "kvstore")
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        self.encoder = encoder
        self.decoder = decoder
        self.logger = logger
    }

    /// Reads `key`, distinguishing `.missing` from `.unreadable` (locked
    /// keychain or missing entitlement) and `.undecodable(_:)` (corrupt or
    /// non-JSON payload).
    public func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        var query = baseQuery(account: key.name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .unreadable }
            do {
                return .found(try decoder.decode(Value.self, from: data))
            } catch {
                logger.error(
                    "Decode failed for key '\(key.name, privacy: .public)': \(error.localizedDescription)"
                )
                return .undecodable(data)
            }
        case errSecItemNotFound:
            return .missing
        default:
            logger.error(
                "Keychain read failed for key '\(key.name, privacy: .public)': OSStatus \(status)"
            )
            return .unreadable
        }
    }

    struct StoreIdentity: Hashable, Sendable {
        let service: String
        let accessGroup: String?
    }

    var storeIdentity: StoreIdentity {
        StoreIdentity(service: service, accessGroup: accessGroup)
    }

    /// Stores `value`. Passing `nil` removes the key.
    @discardableResult
    public func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        guard let value else { return removeValue(for: key) }
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            report("Encode failed", key: key.name, error: error)
            return false
        }

        let query = baseQuery(account: key.name)
        let valueAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility.rawValue,
        ]
        let addQuery = query.merging(valueAttributes) { $1 } as CFDictionary
        let updateQuery = query as CFDictionary
        let updateAttributes = valueAttributes as CFDictionary

        let (failureMessage, status, isTransientRace) = Self.writeWithRetry {
            SecItemAdd(addQuery, nil)
        } update: {
            SecItemUpdate(updateQuery, updateAttributes)
        }
        guard status == errSecSuccess else {
            report(failureMessage, key: key.name, status: status, isTransientRace: isTransientRace)
            return false
        }
        return true
    }

    internal enum AddIfAbsentResult: Equatable, Sendable {
        case added
        case alreadyExists
        case failed
    }

    static func classifyAddIfAbsent(_ status: OSStatus) -> AddIfAbsentResult {
        switch status {
        case errSecSuccess:
            .added
        case errSecDuplicateItem:
            .alreadyExists
        default:
            .failed
        }
    }

    /// Inserts `value` only when no item already exists for `key` (never calls
    /// `SecItemUpdate`), preventing concurrent first-launch writers from
    /// overwriting each other's freshly minted value.
    func addValueIfAbsent<Value: Codable>(_ value: Value, for key: KVKey<Value>) -> AddIfAbsentResult {
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            report("Encode failed", key: key.name, error: error)
            return .failed
        }

        let query = baseQuery(account: key.name)
        let valueAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility.rawValue,
        ]
        let addQuery = query.merging(valueAttributes) { $1 } as CFDictionary
        let status = SecItemAdd(addQuery, nil)
        let result = Self.classifyAddIfAbsent(status)
        if result == .failed {
            report("Keychain add failed", key: key.name, status: status)
        }
        return result
    }

    static func writeWithRetry(
        maxAttempts: Int = 3,
        add: () -> OSStatus,
        update: () -> OSStatus
    ) -> (operation: String, status: OSStatus, isTransientRace: Bool) {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            let addStatus = add()
            switch addStatus {
            case errSecSuccess:
                return ("", errSecSuccess, false)
            case errSecDuplicateItem:
                let updateStatus = update()
                if updateStatus == errSecSuccess {
                    return ("", errSecSuccess, false)
                }
                if updateStatus == errSecItemNotFound {
                    if attempt + 1 < attempts {
                        continue
                    }
                    return ("Keychain update failed", updateStatus, true)
                }
                return ("Keychain update failed", updateStatus, false)
            default:
                return ("Keychain add failed", addStatus, false)
            }
        }
        return ("Keychain add failed", errSecParam, false)
    }

    /// Removes the value for `key`. `errSecItemNotFound` is a no-op; other
    /// failures are logged.
    @discardableResult
    public func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        let query = baseQuery(account: key.name)
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return true }
        logger.error(
            "Keychain delete failed for key '\(key.name, privacy: .public)': OSStatus \(status)"
        )
        return false
    }

    /// Returns `true` if a Keychain item exists for `key`, regardless of
    /// decodability.
    public func contains<Value>(_ key: KVKey<Value>) -> Bool {
        var query = baseQuery(account: key.name)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    enum FailureKind: Equatable, Sendable {
        case environment
        case programmerError
    }

    static func failureKind(for status: OSStatus) -> FailureKind {
        switch status {
        case errSecMissingEntitlement,
            errSecInteractionNotAllowed,
            errSecNotAvailable,
            errSecAuthFailed:
            return .environment
        default:
            return .programmerError
        }
    }

    private func report(_ message: String, key: String, error: any Error) {
        logger.error(
            "\(message, privacy: .public) for key '\(key, privacy: .public)': \(error.localizedDescription)"
        )
        assertionFailure("\(message) for key '\(key)': \(error)")
    }

    private func report(_ message: String, key: String, status: OSStatus, isTransientRace: Bool = false) {
        logger.error(
            "\(message, privacy: .public) for key '\(key, privacy: .public)': OSStatus \(status)"
        )
        if !isTransientRace, Self.failureKind(for: status) == .programmerError {
            assertionFailure("\(message) for key '\(key)': OSStatus \(status)")
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            q[kSecAttrAccessGroup as String] = accessGroup
        }
        return q
    }
}
#endif
