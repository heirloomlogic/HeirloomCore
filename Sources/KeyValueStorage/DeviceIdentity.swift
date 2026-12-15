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
        switch lookup(key) {
        case .found(let existing):
            if existing.contains(where: { !$0.isWhitespace }) {
                return existing
            }
            let minted = UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key)
            }
            return value(key) ?? minted
        case .undecodable(let data):
            if let recovered = DeviceIdentityRecovery.recoverIdentity(fromUndecodable: data) {
                _ = setValue(recovered, for: key)
                return recovered
            }
            let minted = UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key)
            }
            return value(key) ?? minted
        case .unreadable:
            return DeviceIdentitySessionCache.identity(for: self, key: key)
        case .missing:
            let minted = UUID().uuidString
            guard setValue(minted, for: key) else {
                return DeviceIdentitySessionCache.identity(for: self, key: key)
            }
            return value(key) ?? minted
        }
    }
}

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

    static func identity(for store: any KeyValueStore, key: KVKey<String>) -> String {
        #if canImport(Security)
        if let keychain = store as? KeychainKeyValueStore {
            return cachedValue(for: .keychain(keychain.storeIdentity), keyName: key.name)
        }
        #endif
        if let userDefaultsStore = store as? UserDefaultsKeyValueStore {
            return cacheObjectIdentity(userDefaultsStore.defaults, keyName: key.name)
        }
        if type(of: store) is AnyClass {
            return cacheObjectIdentity(store as AnyObject, keyName: key.name)
        }
        return cachedValue(for: .valueType(ObjectIdentifier(type(of: store))), keyName: key.name)
    }

    private static func cacheObjectIdentity(_ object: AnyObject, keyName: String) -> String {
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
                let minted = UUID().uuidString
                slot.values[keyName] = minted
                slots[id] = slot
                return minted
            }
            let minted = UUID().uuidString
            slots[id] = WeakObjectSlot(object: object, values: [keyName: minted])
            return minted
        }
        _ = survivingObjects
        return resolved
    }

    private static func cachedValue(
        for location: DeviceIdentityStoreLocation,
        keyName: String
    ) -> String {
        let cacheKey = SessionIdentityKey(store: location, keyName: keyName)
        return sessionIdentities.withLock { cache in
            if let cached = cache[cacheKey] { return cached }
            let minted = UUID().uuidString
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
