//
//  DeviceIdentity.swift
//  KeyValueStorage
//
//  Shared read-or-mint helper for a stable, anonymous per-install identity.
//

import Foundation
import Synchronization

extension KVKey where Value == String {
    // Preserved raw key string for backwards compatibility with existing installs.
    /// Stable, anonymous per-install identity.
    ///
    /// Back this with a `KeychainKeyValueStore` so the identity survives app
    /// reinstall. Hydrate it once at launch and share it across analytics and
    /// feature-flag bucketing so experiment exposure correlates with analytics.
    public static let deviceID = KVKey<String>("swidux.deviceID")
}

extension KeyValueStore {
    /// Returns a stable per-install identity, minting and persisting a fresh
    /// UUID string on first call.
    ///
    /// - Parameter key: The key to read/write. Defaults to ``KVKey/deviceID``.
    /// - Returns: The existing identity, or a freshly minted-and-persisted one.
    public func deviceIdentity(key: KVKey<String> = .deviceID) -> String {
        let existingSession = DeviceIdentitySessionCache.existingIdentity(for: self, key: key)
        if let inMemory = self as? InMemoryKeyValueStore {
            switch inMemory.resolveOrMintDeviceIdentity(
                for: key,
                preferredCandidate: existingSession,
                recover: DeviceIdentityRecovery.recoverIdentity(fromUndecodable:)
            ) {
            case .resolved(let identity):
                DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
                return identity
            case .unreadable:
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: existingSession)
            case .writeFailed(let candidate):
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: candidate)
            }
        }
        #if canImport(Security)
        if let keychain = self as? KeychainKeyValueStore {
            return resolveKeychainIdentity(keychain, key: key, existingSession: existingSession)
        }
        #endif
        if let userDefaultsStore = self as? UserDefaultsKeyValueStore {
            let outcome = userDefaultsMintLock.withLock { _ -> MintOutcome in
                switch userDefaultsStore.lookup(key) {
                case .found(let existing):
                    if existing.contains(where: { !$0.isWhitespace }) {
                        return .resolved(existing)
                    }
                    let minted = existingSession ?? UUID().uuidString
                    guard userDefaultsStore.setValue(minted, for: key) else {
                        return .fallback(minted)
                    }
                    return .resolved(userDefaultsStore.value(key) ?? minted)
                case .undecodable(let data):
                    if let recovered = DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data) {
                        _ = userDefaultsStore.setValue(recovered, for: key)
                        return .resolved(recovered)
                    }
                    let minted = existingSession ?? UUID().uuidString
                    guard userDefaultsStore.setValue(minted, for: key) else {
                        return .fallback(minted)
                    }
                    return .resolved(userDefaultsStore.value(key) ?? minted)
                case .unreadable:
                    return .fallback(existingSession)
                case .missing:
                    let minted = existingSession ?? UUID().uuidString
                    guard userDefaultsStore.setValue(minted, for: key) else {
                        return .fallback(minted)
                    }
                    return .resolved(userDefaultsStore.value(key) ?? minted)
                }
            }
            switch outcome {
            case .resolved(let identity):
                DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
                return identity
            case .fallback(let preferred):
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: preferred)
            }
        }
        switch lookup(key) {
        case .found(let existing):
            if existing.contains(where: { !$0.isWhitespace }) {
                DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
                return existing
            }
            let minted = existingSession ?? UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: minted)
            }
            DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
            return value(key) ?? minted
        case .undecodable(let data):
            if let recovered = DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data) {
                _ = setValue(recovered, for: key)
                DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
                return recovered
            }
            let minted = existingSession ?? UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: minted)
            }
            DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
            return value(key) ?? minted
        case .unreadable:
            return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: existingSession)
        case .missing:
            let minted = existingSession ?? UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key, preferred: minted)
            }
            DeviceIdentitySessionCache.clearIdentity(for: self, key: key)
            return value(key) ?? minted
        }
    }
}

private let userDefaultsMintLock = Mutex<Void>(())

private enum MintOutcome {
    case resolved(String)
    case fallback(String?)
}

#if canImport(Security)
private func resolveKeychainIdentity(
    _ keychain: KeychainKeyValueStore,
    key: KVKey<String>,
    existingSession: String?
) -> String {
    switch keychain.lookup(key) {
    case .found(let existing):
        if existing.contains(where: { !$0.isWhitespace }) {
            DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
            return existing
        }
        let minted = existingSession ?? UUID().uuidString
        guard keychain.setValue(minted, for: key) else {
            return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: minted)
        }
        DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
        return keychain.value(key) ?? minted
    case .undecodable(let data):
        if let recovered = DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data) {
            _ = keychain.setValue(recovered, for: key)
            DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
            return recovered
        }
        let minted = existingSession ?? UUID().uuidString
        guard keychain.setValue(minted, for: key) else {
            return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: minted)
        }
        DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
        return keychain.value(key) ?? minted
    case .unreadable:
        return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: existingSession)
    case .missing:
        let minted = existingSession ?? UUID().uuidString
        switch keychain.addValueIfAbsent(minted, for: key) {
        case .added:
            DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
            return minted
        case .alreadyExists:
            switch keychain.lookup(key) {
            case .found(let existing) where existing.contains(where: { !$0.isWhitespace }):
                DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
                return existing
            case .undecodable(let data):
                if let recovered = DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data) {
                    DeviceIdentitySessionCache.clearIdentity(for: keychain, key: key)
                    return recovered
                }
                return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: minted)
            case .found, .missing, .unreadable:
                return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: minted)
            }
        case .failed:
            return DeviceIdentitySessionCache.identity(for: keychain, key: key, preferred: minted)
        }
    }
}
#endif

private enum DeviceIdentityStoreLocation: Hashable, Sendable {
    #if canImport(Security)
    case keychain(KeychainKeyValueStore.StoreIdentity)
    #endif
    case valueType(ObjectIdentifier)
}

private enum DeviceIdentityRecovery {
    static func recoverIdentity(fromUndecodable data: Data) -> String? {
        guard let string = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, UUID(uuidString: trimmed) != nil else { return nil }
        return trimmed
    }
}

enum DeviceIdentitySessionCache {
    private struct SessionIdentityKey: Hashable, Sendable {
        let store: DeviceIdentityStoreLocation
        let keyName: String
    }

    private struct WeakObjectSlot: @unchecked Sendable {
        weak var object: AnyObject?
        var values: [String: String]
    }

    private static let sessionIdentities = Mutex<[SessionIdentityKey: String]>([:])
    private static let objectSessionIdentities = Mutex<[ObjectIdentifier: WeakObjectSlot]>([:])

    static var retainedObjectEntryCount: Int {
        objectSessionIdentities.withLock { $0.count }
    }

    static func existingIdentity(for store: any KeyValueStore, key: KVKey<String>) -> String? {
        #if canImport(Security)
        if let keychain = store as? KeychainKeyValueStore {
            let cacheKey = SessionIdentityKey(store: .keychain(keychain.storeIdentity), keyName: key.name)
            return sessionIdentities.withLock { $0[cacheKey] }
        }
        #endif
        if let userDefaultsStore = store as? UserDefaultsKeyValueStore {
            return existingObjectIdentity(userDefaultsStore.defaults, keyName: key.name)
        }
        if type(of: store) is AnyClass {
            return existingObjectIdentity(store as AnyObject, keyName: key.name)
        }
        let cacheKey = SessionIdentityKey(store: .valueType(ObjectIdentifier(type(of: store))), keyName: key.name)
        return sessionIdentities.withLock { $0[cacheKey] }
    }

    static func identity(for store: any KeyValueStore, key: KVKey<String>, preferred: String? = nil) -> String {
        #if canImport(Security)
        if let keychain = store as? KeychainKeyValueStore {
            return cachedValue(for: .keychain(keychain.storeIdentity), keyName: key.name, preferred: preferred)
        }
        #endif
        if let userDefaultsStore = store as? UserDefaultsKeyValueStore {
            return cacheObjectIdentity(userDefaultsStore.defaults, keyName: key.name, preferred: preferred)
        }
        if type(of: store) is AnyClass {
            return cacheObjectIdentity(store as AnyObject, keyName: key.name, preferred: preferred)
        }
        return cachedValue(for: .valueType(ObjectIdentifier(type(of: store))), keyName: key.name, preferred: preferred)
    }

    static func clearIdentity(for store: any KeyValueStore, key: KVKey<String>) {
        #if canImport(Security)
        if let keychain = store as? KeychainKeyValueStore {
            let cacheKey = SessionIdentityKey(store: .keychain(keychain.storeIdentity), keyName: key.name)
            _ = sessionIdentities.withLock { $0.removeValue(forKey: cacheKey) }
            return
        }
        #endif
        if let userDefaultsStore = store as? UserDefaultsKeyValueStore {
            clearObjectIdentity(userDefaultsStore.defaults, keyName: key.name)
            return
        }
        if type(of: store) is AnyClass {
            clearObjectIdentity(store as AnyObject, keyName: key.name)
            return
        }
        let cacheKey = SessionIdentityKey(store: .valueType(ObjectIdentifier(type(of: store))), keyName: key.name)
        _ = sessionIdentities.withLock { $0.removeValue(forKey: cacheKey) }
    }

    private static func existingObjectIdentity(_ object: AnyObject, keyName: String) -> String? {
        let id = ObjectIdentifier(object)
        return objectSessionIdentities.withLock { slots in
            guard let slot = slots[id], slot.object === object else { return nil }
            return slot.values[keyName]
        }
    }

    private static func clearObjectIdentity(_ object: AnyObject, keyName: String) {
        let id = ObjectIdentifier(object)
        objectSessionIdentities.withLock { slots in
            guard var slot = slots[id], slot.object === object else { return }
            slot.values.removeValue(forKey: keyName)
            if slot.values.isEmpty {
                slots.removeValue(forKey: id)
            } else {
                slots[id] = slot
            }
        }
    }

    private static func cacheObjectIdentity(_ object: AnyObject, keyName: String, preferred: String?) -> String {
        let id = ObjectIdentifier(object)
        var survivingObjects: [AnyObject] = []
        let resolved = objectSessionIdentities.withLock { slots in
            var nextSlots: [ObjectIdentifier: WeakObjectSlot] = [:]
            nextSlots.reserveCapacity(slots.count)
            for (slotID, slot) in slots {
                if let alive = slot.object {
                    survivingObjects.append(alive)
                    nextSlots[slotID] = slot
                }
            }
            slots = nextSlots
            if var slot = slots[id], slot.object === object {
                if let cached = slot.values[keyName] {
                    return cached
                }
                let minted = preferred ?? UUID().uuidString
                slot.values[keyName] = minted
                slots[id] = slot
                return minted
            }
            let minted = preferred ?? UUID().uuidString
            slots[id] = WeakObjectSlot(object: object, values: [keyName: minted])
            return minted
        }
        _ = survivingObjects
        return resolved
    }

    private static func cachedValue(
        for location: DeviceIdentityStoreLocation,
        keyName: String,
        preferred: String?
    ) -> String {
        let cacheKey = SessionIdentityKey(store: location, keyName: keyName)
        return sessionIdentities.withLock { cache in
            if let cached = cache[cacheKey] { return cached }
            let minted = preferred ?? UUID().uuidString
            cache[cacheKey] = minted
            return minted
        }
    }
}

#if canImport(Security)
extension KeychainKeyValueStore {
    static func recoverIdentity(fromUndecodable data: Data) -> String? {
        DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data)
    }

    func sessionIdentity(for key: KVKey<String>) -> String {
        DeviceIdentitySessionCache.identity(for: self, key: key)
    }
}
#endif
