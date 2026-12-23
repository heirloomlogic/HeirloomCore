//
//  ResilientPaywallService.swift
//  PaywallCore
//

public import Foundation
internal import HeirloomSupport
public import KeyValueStorage
import Synchronization

/// `Codable` mirror of ``EntitlementSnapshot`` so the last-known-good
/// entitlement can be persisted through a `SecureKeyValueStore`.
struct CachedEntitlement: Codable, Sendable, Equatable {
    var isPro: Bool
    var hasPermanentLicense: Bool
    var isInBillingGracePeriod: Bool
    var trial: TrialStatus
    var cachedAt: Date
    var lastSeenAt: Date?

    private enum CodingKeys: String, CodingKey {
        case isPro
        case hasPermanentLicense
        case isInBillingGracePeriod
        case trial
        case cachedAt
        case lastSeenAt
    }

    init(
        isPro: Bool,
        hasPermanentLicense: Bool,
        isInBillingGracePeriod: Bool = false,
        trial: TrialStatus = .none,
        cachedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.isPro = isPro || isInBillingGracePeriod
        self.hasPermanentLicense = hasPermanentLicense
        self.isInBillingGracePeriod = isInBillingGracePeriod
        self.trial = trial
        self.cachedAt = cachedAt
        self.lastSeenAt = lastSeenAt
    }

    init(
        _ snapshot: EntitlementSnapshot,
        cachedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.isPro = snapshot.isPro || snapshot.isInBillingGracePeriod
        self.hasPermanentLicense = snapshot.hasPermanentLicense
        self.isInBillingGracePeriod = snapshot.isInBillingGracePeriod
        self.trial = snapshot.trial
        self.cachedAt = cachedAt
        self.lastSeenAt = lastSeenAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedIsPro = try container.decode(Bool.self, forKey: .isPro)
        self.hasPermanentLicense = try container.decode(Bool.self, forKey: .hasPermanentLicense)
        self.isInBillingGracePeriod =
            try container.decodeIfPresent(Bool.self, forKey: .isInBillingGracePeriod) ?? false
        self.isPro = decodedIsPro || self.isInBillingGracePeriod
        self.trial = try container.decodeIfPresent(TrialStatus.self, forKey: .trial) ?? .none
        self.cachedAt = try container.decode(Date.self, forKey: .cachedAt)
        self.lastSeenAt = try container.decodeIfPresent(Date.self, forKey: .lastSeenAt)
    }

    func hasSameEntitlement(as other: CachedEntitlement) -> Bool {
        isPro == other.isPro
            && hasPermanentLicense == other.hasPermanentLicense
            && isInBillingGracePeriod == other.isInBillingGracePeriod
            && trial == other.trial
    }

    func usableSnapshot(
        maxCacheAgeInterval: TimeInterval,
        currentTime: Date,
        highestObservedTime: Date?,
        source: EntitlementSnapshot.Source
    ) -> EntitlementSnapshot? {
        let skewTolerance = min(60, maxCacheAgeInterval)
        let highWater = [cachedAt, lastSeenAt, highestObservedTime].compactMap { $0 }.max() ?? cachedAt
        let effectiveTime = max(currentTime, highWater)
        let age = currentTime.timeIntervalSince(cachedAt)
        let effectiveAge = effectiveTime.timeIntervalSince(cachedAt)
        let clockRolledBack =
            currentTime.timeIntervalSince(highWater) < -skewTolerance
            || age < -skewTolerance
        if !clockRolledBack, effectiveAge <= maxCacheAgeInterval {
            let resolvedIsPro: Bool
            let resolvedGrace: Bool
            let resolvedTrial: TrialStatus
            switch trial {
            case .active(let startedAt, let expiresAt):
                if effectiveTime >= expiresAt
                    || currentTime < startedAt.addingTimeInterval(-skewTolerance)
                {
                    resolvedTrial = .expired(endedAt: expiresAt)
                    resolvedIsPro = false
                    resolvedGrace = false
                } else {
                    resolvedTrial = .active(startedAt: startedAt, expiresAt: expiresAt)
                    resolvedIsPro = isPro
                    resolvedGrace = isInBillingGracePeriod
                }
            case .none, .expired:
                resolvedTrial = trial
                resolvedIsPro = isPro
                resolvedGrace = isInBillingGracePeriod
            }
            return EntitlementSnapshot(
                isPro: resolvedIsPro,
                hasPermanentLicense: hasPermanentLicense,
                isInBillingGracePeriod: resolvedGrace,
                trial: resolvedTrial,
                source: source
            )
        }
        if clockRolledBack, case .active(_, let expiresAt) = trial {
            return EntitlementSnapshot(
                isPro: false,
                hasPermanentLicense: hasPermanentLicense,
                isInBillingGracePeriod: false,
                trial: .expired(endedAt: expiresAt),
                source: source
            )
        }
        guard hasPermanentLicense else { return nil }
        return EntitlementSnapshot(isPro: false, hasPermanentLicense: true, source: source)
    }

    func advancedForReadIfNeeded(
        maxCacheAgeInterval: TimeInterval,
        currentTime: Date
    ) -> CachedEntitlement? {
        let persistedHighWater = max(cachedAt, lastSeenAt ?? cachedAt)
        guard currentTime > persistedHighWater else { return nil }
        let skewTolerance = min(60, maxCacheAgeInterval)
        let writeThrottle = min(30, max(1, skewTolerance / 2))
        let crossedCacheExpiry =
            persistedHighWater.timeIntervalSince(cachedAt) <= maxCacheAgeInterval
            && currentTime.timeIntervalSince(cachedAt) > maxCacheAgeInterval
        let crossedTrialExpiry: Bool =
            if case .active(_, let expiresAt) = trial {
                persistedHighWater < expiresAt && currentTime >= expiresAt
            } else {
                false
            }
        guard
            currentTime.timeIntervalSince(persistedHighWater) >= writeThrottle
                || crossedCacheExpiry
                || crossedTrialExpiry
        else {
            return nil
        }
        var updated = self
        updated.lastSeenAt = currentTime
        return updated
    }
}

extension KVKey where Value == CachedEntitlement {
    // Preserved raw key string for backwards compatibility with existing Keychain installs.
    static let lastKnownEntitlement = KVKey<CachedEntitlement>(
        "swidux.paywall.lastKnownEntitlement.v3"
    )
}

/// Wraps a ``PaywallService`` so a transient failure to read entitlements never
/// presents a previously-seen paid user as free.
///
/// Back the cache with `KeychainKeyValueStore` rather than `UserDefaults` so
/// cached entitlements are stored encrypted outside user-editable plists.
public struct ResilientPaywallService: PaywallService, RedeemableProductIDProvider, EntitlementCacheRecording {
    private let base: any PaywallService
    private let store: any SecureKeyValueStore
    private let maxAttempts: Int
    private let seedsFromCache: Bool
    private let maxCacheAgeInterval: TimeInterval
    private let retryBaseDelay: Duration
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let ordering = EntitlementCacheOrdering()

    package var configuredProductIDs: Set<String>? {
        (base as? any RedeemableProductIDProvider)?.configuredProductIDs
    }

    package func captureCacheFence() -> EntitlementCacheFence {
        EntitlementCacheFence(epoch: ordering.state.withLock { $0.epoch })
    }

    package func isCacheFenceCurrent(_ fence: EntitlementCacheFence) -> Bool {
        ordering.state.withLock { $0.epoch == fence.epoch }
    }

    @discardableResult
    package func recordEntitlement(
        _ snapshot: EntitlementSnapshot,
        fence: EntitlementCacheFence
    ) -> Bool {
        persist(snapshot, by: .purchase(epoch: fence.epoch))
    }

    /// Creates a resilient decorator around `base`, persisting last-known-good
    /// through `store`.
    public init(
        base: any PaywallService,
        store: any SecureKeyValueStore,
        maxAttempts: Int = 2,
        seedsFromCache: Bool = true,
        maxCacheAge: Duration = .seconds(72 * 3600),
        retryBaseDelay: Duration = .milliseconds(300),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            base: base,
            store: store,
            maxAttempts: maxAttempts,
            seedsFromCache: seedsFromCache,
            maxCacheAge: maxCacheAge,
            retryBaseDelay: retryBaseDelay,
            now: now,
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    init(
        base: any PaywallService,
        store: any SecureKeyValueStore,
        maxAttempts: Int = 2,
        seedsFromCache: Bool = true,
        maxCacheAge: Duration = .seconds(72 * 3600),
        retryBaseDelay: Duration = .milliseconds(300),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.base = base
        self.store = store
        self.maxAttempts = maxAttempts
        self.seedsFromCache = seedsFromCache
        self.maxCacheAgeInterval = max(0, maxCacheAge.timeInterval)
        self.retryBaseDelay = retryBaseDelay
        self.now = now
        self.sleep = sleep
    }

    /// Reads the last persisted entitlement snapshot from `store` while enforcing
    /// staleness, offline trial expiry, and clock-rollback protections matching
    /// ``ResilientPaywallService``.
    ///
    /// - Parameters:
    ///   - store: Secure storage populated by ``ResilientPaywallService``.
    ///   - maxCacheAge: Maximum cache age honoring `isPro` (defaults to 72 hours).
    ///   - now: Reference timestamp for staleness and trial-expiry checks.
    /// - Returns: A usable cached ``EntitlementSnapshot``, or `nil` if absent or unusable.
    public static func cachedSnapshot(
        from store: any SecureKeyValueStore,
        maxCacheAge: Duration = .seconds(72 * 3600),
        now: Date = Date()
    ) -> EntitlementSnapshot? {
        let cached: CachedEntitlement? =
            switch store.lookup(.lastKnownEntitlement) {
            case .found(let entry):
                entry
            case .undecodable:
                {
                    _ = store.removeValue(for: .lastKnownEntitlement)
                    return nil
                }()
            case .missing, .unreadable:
                nil
            }
        let maxCacheAgeInterval = max(0, maxCacheAge.timeInterval)
        guard let cached else {
            return nil
        }
        if let updated = cached.advancedForReadIfNeeded(
            maxCacheAgeInterval: maxCacheAgeInterval,
            currentTime: now
        ) {
            _ = store.setValue(updated, for: .lastKnownEntitlement)
        }
        return cached.usableSnapshot(
            maxCacheAgeInterval: maxCacheAgeInterval,
            currentTime: now,
            highestObservedTime: nil,
            source: .cache
        )
    }

    /// Fetches the current entitlement status, retrying up to `maxAttempts`
    /// with exponential backoff and falling back to the persisted cache if needed.
    public func customerInfo() async throws -> EntitlementSnapshot {
        let generation = beginRequest()
        var lastError: (any Error)?
        var superseded = false
        attempts: for attempt in 1...max(1, maxAttempts) {
            if Task.isCancelled { break }
            if !isCurrent(generation) {
                superseded = true
                break
            }
            if attempt > 1 {
                do {
                    try await sleep(backoffDelay(beforeAttempt: attempt))
                } catch {
                    break
                }
            }
            if Task.isCancelled { break }
            if !isCurrent(generation) {
                superseded = true
                break
            }
            do {
                let snapshot = try await base.customerInfo()
                guard persist(snapshot, by: .read(generation)) else {
                    superseded = true
                    break attempts
                }
                return snapshot
            } catch let error as CancellationError {
                lastError = error
                break attempts
            } catch {
                lastError = error
            }
        }
        if let cached = readCache(),
            let usable = usableSnapshot(
                from: cached.entry,
                highestObservedTime: cached.highestObservedTime,
                observedAt: cached.observedAt
            )
        {
            return usable
        }
        if Task.isCancelled { throw CancellationError() }
        if superseded || !isCurrent(generation) { throw EntitlementReadError.superseded }
        throw lastError ?? EntitlementReadError.superseded
    }

    /// Long-lived stream of entitlement updates, optionally seeded with the
    /// persisted last-known-good snapshot before live data arrives.
    public func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        let base = self.base
        let seedsFromCache = self.seedsFromCache
        let service = self
        let openedEpoch = ordering.state.withLock { $0.epoch }
        return AsyncStream { continuation in
            if seedsFromCache, let cached = service.readCache(),
                let usable = service.usableSnapshot(
                    from: cached.entry,
                    highestObservedTime: cached.highestObservedTime,
                    observedAt: cached.observedAt,
                    source: .cacheSeed
                )
            {
                continuation.yield(usable)
            }
            let task = Task {
                if !Task.isCancelled {
                    for await snapshot in base.customerInfoStream() {
                        if Task.isCancelled { break }
                        guard service.persistStream(snapshot, openedEpoch: openedEpoch) else { break }
                        continuation.yield(snapshot)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Restores previously completed purchases, forwarding to the base service
    /// and persisting on success.
    public func restorePurchases() async throws -> EntitlementSnapshot {
        try Task.checkCancellation()
        let (epoch, started) = ordering.state.withLock { state in
            state.sequence += 1
            return (state.epoch, state.sequence)
        }
        let snapshot = try await base.restorePurchases()
        try Task.checkCancellation()
        guard persist(snapshot, by: .restore(epoch: epoch, started: started)) else {
            try Task.checkCancellation()
            if let cached = readCache(),
                let usable = usableSnapshot(
                    from: cached.entry,
                    highestObservedTime: cached.highestObservedTime,
                    observedAt: cached.observedAt
                )
            {
                return usable
            }
            throw EntitlementReadError.superseded
        }
        return snapshot
    }

    /// Non-throwing read for callers that always want a snapshot, degrading to
    /// free only for a genuinely-unknown user.
    public func currentSnapshot() async -> EntitlementSnapshot {
        (try? await customerInfo()) ?? EntitlementSnapshot()
    }

    /// Forgets the persisted last-known-good entitlement.
    @discardableResult
    public func clearCache() -> Bool {
        let baseCleared = base.clearCache()
        let removed = ordering.state.withLock { state in
            state.sequence += 1
            state.accepted = state.sequence
            state.epoch += 1
            state.streamFenced = true
            state.highestObservedTime = nil
            let removed = store.removeValue(for: .lastKnownEntitlement)
            state.pendingSync = removed ? nil : .clear
            return removed
        }
        return removed && baseCleared
    }

    // MARK: - Cache

    private func beginRequest() -> UInt64 {
        ordering.state.withLock { state in
            state.sequence += 1
            return state.sequence
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        ordering.state.withLock { generation >= $0.accepted }
    }

    private enum CacheWriter {
        case read(UInt64)
        case restore(epoch: UInt64, started: UInt64)
        case purchase(epoch: UInt64)
    }

    private func persistStream(
        _ snapshot: EntitlementSnapshot,
        openedEpoch: UInt64
    ) -> Bool {
        ordering.state.withLock { state in
            guard !Task.isCancelled else { return false }
            guard !state.streamFenced, openedEpoch == state.epoch else {
                return true
            }
            guard snapshot.source == .live else { return true }
            state.sequence += 1
            state.accepted = state.sequence
            state.lastStreamWrite = state.sequence
            let currentTime = now()
            state.highestObservedTime = currentTime
            let cached = CachedEntitlement(snapshot, cachedAt: currentTime, lastSeenAt: currentTime)
            let stored = store.setValue(cached, for: .lastKnownEntitlement)
            state.pendingSync = stored ? nil : .write(cached)
            return true
        }
    }

    private func persist(_ snapshot: EntitlementSnapshot, by writer: CacheWriter) -> Bool {
        ordering.state.withLock { state in
            switch writer {
            case .read(let generation):
                guard !Task.isCancelled, generation >= state.accepted else { return false }
            case .restore(let epoch, let started):
                guard !Task.isCancelled, epoch == state.epoch, state.lastStreamWrite < started else {
                    return false
                }
            case .purchase(let epoch):
                guard epoch == state.epoch else { return false }
            }
            guard snapshot.source == .live else { return true }
            let wasFenced = state.streamFenced
            switch writer {
            case .read(let generation):
                state.accepted = generation
            case .restore:
                state.sequence += 1
                state.accepted = state.sequence
            case .purchase:
                state.sequence += 1
                state.accepted = state.sequence
                state.lastStreamWrite = state.sequence
            }
            if wasFenced {
                state.streamFenced = false
            }
            let currentTime = now()
            state.highestObservedTime = currentTime
            let cached = CachedEntitlement(snapshot, cachedAt: currentTime, lastSeenAt: currentTime)
            let stored = store.setValue(cached, for: .lastKnownEntitlement)
            state.pendingSync = stored ? nil : .write(cached)
            return true
        }
    }

    private func readCache() -> (
        entry: CachedEntitlement,
        highestObservedTime: Date?,
        observedAt: Date
    )? {
        ordering.state.withLock { state in
            let currentTime = now()
            switch state.pendingSync {
            case .clear:
                if store.removeValue(for: .lastKnownEntitlement) {
                    state.pendingSync = nil
                }
                return nil
            case .write(let pending):
                let entryToPersist =
                    pending.advancedForReadIfNeeded(
                        maxCacheAgeInterval: maxCacheAgeInterval,
                        currentTime: currentTime
                    ) ?? pending
                let persistedHighWater = max(
                    entryToPersist.cachedAt,
                    entryToPersist.lastSeenAt ?? entryToPersist.cachedAt
                )
                state.highestObservedTime =
                    [state.highestObservedTime, persistedHighWater, currentTime]
                    .compactMap { $0 }
                    .max()
                if store.setValue(entryToPersist, for: .lastKnownEntitlement) {
                    state.pendingSync = nil
                } else {
                    state.pendingSync = .write(entryToPersist)
                }
                return (entryToPersist, state.highestObservedTime, currentTime)
            case nil:
                switch store.lookup(.lastKnownEntitlement) {
                case .found(let cached):
                    let entryToReturn: CachedEntitlement
                    if let updated = cached.advancedForReadIfNeeded(
                        maxCacheAgeInterval: maxCacheAgeInterval,
                        currentTime: currentTime
                    ) {
                        if !store.setValue(updated, for: .lastKnownEntitlement) {
                            state.pendingSync = .write(updated)
                        }
                        entryToReturn = updated
                    } else {
                        entryToReturn = cached
                    }
                    let observedHighWater = max(
                        entryToReturn.cachedAt,
                        entryToReturn.lastSeenAt ?? entryToReturn.cachedAt
                    )
                    state.highestObservedTime =
                        [state.highestObservedTime, observedHighWater, currentTime]
                        .compactMap { $0 }
                        .max()
                    return (entryToReturn, state.highestObservedTime, currentTime)
                case .undecodable:
                    _ = store.removeValue(for: .lastKnownEntitlement)
                    return nil
                case .missing, .unreadable:
                    return nil
                }
            }
        }
    }

    private func usableSnapshot(
        from cached: CachedEntitlement,
        highestObservedTime: Date?,
        observedAt: Date,
        source: EntitlementSnapshot.Source = .cache
    ) -> EntitlementSnapshot? {
        cached.usableSnapshot(
            maxCacheAgeInterval: maxCacheAgeInterval,
            currentTime: observedAt,
            highestObservedTime: highestObservedTime,
            source: source
        )
    }

    // MARK: - Retry

    func backoffDelay(beforeAttempt attempt: Int) -> Duration {
        let doublings = min(20, max(0, attempt - 2))
        let rawBase = retryBaseDelay.timeInterval
        let baseSeconds = rawBase.isFinite ? max(0, rawBase) : 0
        let scaled = baseSeconds * pow(2, Double(doublings))
        let jittered = scaled * Double.random(in: 0.8...1.2)
        let maxDelaySeconds: TimeInterval = 1e12
        let clamped = jittered.isFinite ? min(maxDelaySeconds, max(0, jittered)) : maxDelaySeconds
        return .seconds(clamped)
    }
}

private final class EntitlementCacheOrdering: Sendable {
    enum PendingCacheSync {
        case clear
        case write(CachedEntitlement)
    }

    struct State {
        var sequence: UInt64 = 0
        var accepted: UInt64 = 0
        var epoch: UInt64 = 0
        var streamFenced = false
        var lastStreamWrite: UInt64 = 0
        var highestObservedTime: Date?
        var pendingSync: PendingCacheSync?
    }

    let state = Mutex(State())
}

/// Errors thrown when an entitlement read or restore is superseded by a newer
/// live result or cache clear.
public enum EntitlementReadError: LocalizedError, Sendable, Equatable, Hashable {
    /// A newer live snapshot, stream update, or cache clear superseded this operation.
    case superseded

    /// Human-readable description of the error.
    public var errorDescription: String? { "A newer entitlement result superseded this read." }
}
