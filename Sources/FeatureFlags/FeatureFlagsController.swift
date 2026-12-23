//
//  FeatureFlagsController.swift
//  FeatureFlags
//

#if canImport(Observation)
import Dispatch
public import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
internal import HeirloomSupport
public import KeyValueStorage
public import Observation
import Synchronization

private let featureFlagsControllerLogger = KitLogger(
    subsystem: "com.heirloomlogic.core",
    category: "featureflags"
)

/// Observable controller that fetches, caches, evaluates, and records exposures
/// for remote feature flags without requiring a Redux store.
@Observable
@MainActor
public final class FeatureFlagsController {
    let instanceID = UUID()

    /// Current active feature-flags config.
    public private(set) var config: FeatureFlagsConfig
    /// Active local debug overrides keyed by flag key.
    public private(set) var localOverrides: [String: FlagValue] = [:]
    /// Per-install fallback bucketing identity.
    public var deviceID: String
    /// Optional signed-in user bucketing identity (beats `deviceID` when non-blank).
    public var userID: String?
    /// Timestamp of the last successful network fetch, or `nil`.
    public private(set) var lastFetchedAt: Date?
    /// Summary of the most recent failed fetch or invalid config, or `nil`.
    public private(set) var lastFetchError: String?
    /// `true` while a refresh request is in flight.
    public private(set) var isFetching = false
    /// Incremented on ``resetExposures()`` so mounted SwiftUI exposure modifiers re-fire.
    public private(set) var exposureEpoch: UInt64 = 0
    /// Callback invoked synchronously when a new `(bucketingID, key, value)` exposure occurs.
    @ObservationIgnored
    public var onExposure: (@Sendable (FlagExposure) -> Void)?

    var defaultBucketingID: String {
        FlagEvaluator.normalizedIdentity(userID)
            ?? FlagEvaluator.normalizedIdentity(deviceID)
            ?? ""
    }

    private let service: any FeatureFlagsService
    private let refreshPolicy: RefreshPolicy
    private let fetchTimeout: Duration
    private let configWriter: ConfigWriter
    private let now: @Sendable () -> Date
    var monotonicNow: @MainActor () -> ContinuousClock.Instant = { .now }
    private var lastFetchedMonotonic: (wallDate: Date, instant: ContinuousClock.Instant)?
    private let refreshGeneration = RefreshGeneration()
    private let taskTracker = ActiveRefreshTracker()
    private var exposedByIdentity: Set<ExposureKey> = []
    let failureLog = FetchFailureLog(channel: "Feature flags", category: "featureflags")

    var endpoint: URL? { (service as? HTTPFeatureFlagsService)?.url }

    /// Creates a feature-flags controller hydrated from `keyValueStore`.
    public init(
        service: any FeatureFlagsService,
        keyValueStore: any KeyValueStore,
        deviceID: String,
        userID: String? = nil,
        defaultConfig: FeatureFlagsConfig? = nil,
        refreshPolicy: RefreshPolicy = .automatic,
        fetchTimeout: Duration = .seconds(30),
        onExposure: (@Sendable (FlagExposure) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.service = service
        self.deviceID = FlagEvaluator.normalizedIdentity(deviceID) ?? ""
        self.userID = FlagEvaluator.normalizedIdentity(userID)
        self.refreshPolicy = refreshPolicy
        self.fetchTimeout = fetchTimeout
        self.onExposure = onExposure
        self.now = now
        self.configWriter = ConfigWriter(keyValueStore, cacheScope: service.cacheScope)
        self.config = FlagEvaluator.hydratedConfig(
            from: keyValueStore,
            service: service,
            defaultConfig: defaultConfig
        )
    }

    deinit {
        refreshGeneration.bump()
        taskTracker.cancel()
    }

    // MARK: - Refresh

    /// Fetches updated flags from `service`, debounced by ``RefreshPolicy``
    /// unless `force` is `true`.
    public func refresh(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !force {
            guard !isFetching, !shouldDebounce() else { return }
        }
        isFetching = true
        let token = refreshGeneration.bump()
        let service = self.service
        let timeout = self.fetchTimeout
        let now = self.now
        let refreshGeneration = self.refreshGeneration

        let workTask = Task<Void, Never> { @MainActor [weak self] in
            do {
                let fetchedConfig = try await Self.fetch(from: service, timeout: timeout)
                if !fetchedConfig.isValid, let errorMessage = fetchedConfig.validationErrorMessage() {
                    throw InvalidFeatureFlagsConfig(message: errorMessage)
                }
                try Task.checkCancellation()
                let fetchedAt = now()
                guard let self, !Task.isCancelled, refreshGeneration.isCurrent(token) else {
                    if let self, refreshGeneration.isCurrent(token) {
                        self.isFetching = false
                    }
                    return
                }
                self.failureLog.succeeded()
                let isRedundant =
                    self.lastFetchedAt != nil
                    && self.config == fetchedConfig
                    && self.configWriter.isPersisted(fetchedConfig)
                self.config = fetchedConfig
                self.lastFetchedAt = fetchedAt
                self.lastFetchedMonotonic = (wallDate: fetchedAt, instant: self.monotonicNow())
                self.lastFetchError = nil
                self.isFetching = false
                if !isRedundant {
                    self.configWriter.stage(fetchedConfig)
                    await self.configWriter.flush()
                }
            } catch let error
                where error is CancellationError
                || (error as? URLError)?.code == .cancelled
                || Task.isCancelled
            {
                guard let self, refreshGeneration.isCurrent(token) else { return }
                self.isFetching = false
            } catch {
                guard let self, refreshGeneration.isCurrent(token) else { return }
                self.failureLog.failed(error, endpoint: self.endpoint)
                self.lastFetchError = FetchFailureLog.summary(of: error)
                self.isFetching = false
            }
        }
        taskTracker.replace(with: workTask, token: token)

        await withTaskCancellationHandler {
            await workTask.value
            taskTracker.clearIfCurrent(token)
        } onCancel: {
            workTask.cancel()
            Task { @MainActor [weak self] in
                guard let self, refreshGeneration.isCurrent(token) else { return }
                _ = refreshGeneration.bump()
                self.isFetching = false
            }
        }
    }

    /// Waits for any staged persistence writes to finish.
    public func flush() async {
        await configWriter.flush()
    }

    /// Cancels any active refresh without clearing cached configuration.
    public func cancel() {
        _ = refreshGeneration.bump()
        taskTracker.cancel()
        isFetching = false
    }

    // MARK: - Reads & Overrides

    /// Evaluates a boolean flag.
    public func isEnabled(_ flag: BoolFlag, bucketingID: String? = nil) -> Bool {
        FlagEvaluator.isEnabled(
            flag,
            config: config,
            localOverrides: localOverrides,
            bucketingID: FlagEvaluator.normalizedIdentity(bucketingID) ?? defaultBucketingID
        )
    }

    /// Evaluates a variant flag.
    public func variant<Variant>(
        of flag: VariantFlag<Variant>,
        bucketingID: String? = nil
    ) -> Variant where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
        FlagEvaluator.variant(
            of: flag,
            config: config,
            localOverrides: localOverrides,
            bucketingID: FlagEvaluator.normalizedIdentity(bucketingID) ?? defaultBucketingID
        )
    }

    /// Evaluates a scalar value flag.
    public func value<Value: FlagScalar>(of flag: ValueFlag<Value>) -> Value {
        FlagEvaluator.value(of: flag, config: config, localOverrides: localOverrides)
    }

    /// Installs a local override value for `key`, ignoring non-finite `Double`s.
    public func setOverride(_ value: FlagValue, for key: String) {
        guard value.isFinite else {
            let safeKey = FeatureFlagsConfig.sanitizeDiagnostic(key)
            featureFlagsControllerLogger.warning(
                "Refusing non-finite Double override for flag '\(safeKey)'."
            )
            return
        }
        localOverrides[key] = value
    }

    /// Removes a local override for `key`.
    public func removeOverride(for key: String) {
        localOverrides.removeValue(forKey: key)
    }

    /// Removes all local overrides.
    public func clearOverrides() {
        localOverrides.removeAll()
    }

    // MARK: - Exposures

    /// Records a session-deduplicated exposure if `flag` resolved from a remote
    /// definition or local override (falling back to Swift default records nothing).
    public func recordExposure(of flag: BoolFlag, bucketingID: String? = nil) {
        let effectiveID = FlagEvaluator.normalizedIdentity(bucketingID) ?? defaultBucketingID
        guard
            let evaluated = FlagEvaluator.rawIsEnabled(
                flag,
                config: config,
                localOverrides: localOverrides,
                bucketingID: effectiveID
            )
        else { return }
        emitExposure(key: flag.key, value: .bool(evaluated), bucketingID: effectiveID)
    }

    /// Records a session-deduplicated exposure for a variant flag when assigned
    /// by remote config or local override.
    public func recordExposure<Variant>(
        of flag: VariantFlag<Variant>,
        bucketingID: String? = nil
    ) where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
        let effectiveID = FlagEvaluator.normalizedIdentity(bucketingID) ?? defaultBucketingID
        guard
            let evaluated = FlagEvaluator.rawVariant(
                of: flag,
                config: config,
                localOverrides: localOverrides,
                bucketingID: effectiveID
            )
        else { return }
        emitExposure(key: flag.key, value: .string(evaluated.rawValue), bucketingID: effectiveID)
    }

    /// Records a session-deduplicated exposure for a scalar value flag when
    /// resolved from remote config or local override.
    public func recordExposure<Value: FlagScalar>(of flag: ValueFlag<Value>) {
        let effectiveID = defaultBucketingID
        guard
            let evaluated = FlagEvaluator.rawValue(
                of: flag,
                config: config,
                localOverrides: localOverrides
            )
        else { return }
        emitExposure(key: flag.key, value: evaluated.flagValue, bucketingID: effectiveID)
    }

    /// Clears all session-deduplicated exposure records and advances ``exposureEpoch``.
    public func resetExposures() {
        exposedByIdentity.removeAll()
        exposureEpoch &+= 1
    }

    // MARK: - Internals

    private func emitExposure(key: String, value: FlagValue, bucketingID: String) {
        guard let onExposure else { return }
        let dedupeKey = ExposureKey(bucketingID: bucketingID, key: key, value: value)
        guard exposedByIdentity.insert(dedupeKey).inserted else { return }
        onExposure(FlagExposure(key: key, value: value, bucketingID: bucketingID))
    }

    private func shouldDebounce() -> Bool {
        guard case .automatic(let minInterval) = refreshPolicy,
            let lastFetched = lastFetchedAt
        else {
            return false
        }
        let elapsed = now().timeIntervalSince(lastFetched)
        guard elapsed >= 0 && elapsed < minInterval.timeInterval else {
            return false
        }
        if let recorded = lastFetchedMonotonic, recorded.wallDate == lastFetched {
            let monotonicElapsed = recorded.instant.duration(to: monotonicNow())
            guard monotonicElapsed >= .zero && monotonicElapsed < minInterval else {
                return false
            }
        }
        return true
    }

    private nonisolated static func fetch(
        from service: any FeatureFlagsService,
        timeout: Duration
    ) async throws -> FeatureFlagsConfig {
        try Task.checkCancellation()
        guard timeout > .zero else {
            let config = try await service.fetch()
            try Task.checkCancellation()
            return config
        }
        let clampedTimeout = min(timeout, .seconds(31_536_000))
        let (outcomes, outcome) = AsyncStream<Result<FeatureFlagsConfig, any Error>>.makeStream()
        let fetchTask = Task {
            do {
                try Task.checkCancellation()
                outcome.yield(.success(try await service.fetch()))
            } catch {
                outcome.yield(.failure(error))
            }
        }
        let timerTask = Task {
            try await Task.sleep(for: clampedTimeout)
            outcome.yield(.failure(FetchTimedOut(timeout: clampedTimeout)))
        }
        return try await withTaskCancellationHandler {
            defer {
                fetchTask.cancel()
                timerTask.cancel()
                outcome.finish()
            }
            var first = outcomes.makeAsyncIterator()
            guard let result = await first.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            fetchTask.cancel()
            timerTask.cancel()
            outcome.finish()
        }
    }
}

private final class RefreshGeneration: Sendable {
    private let token = Mutex<UInt64>(0)

    @discardableResult
    func bump() -> UInt64 {
        token.withLock { value in
            value &+= 1
            return value
        }
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        token.withLock { $0 == candidate }
    }
}

private final class ActiveRefreshTracker: Sendable {
    private let current = Mutex<(token: UInt64, task: Task<Void, Never>)?>(nil)

    func replace(with task: Task<Void, Never>, token: UInt64) {
        let previous = current.withLock { slot -> Task<Void, Never>? in
            let prev = slot?.task
            slot = (token, task)
            return prev
        }
        previous?.cancel()
    }

    func clearIfCurrent(_ token: UInt64) {
        current.withLock { slot in
            if slot?.token == token {
                slot = nil
            }
        }
    }

    func cancel() {
        let task = current.withLock { slot -> Task<Void, Never>? in
            let existing = slot?.task
            slot = nil
            return existing
        }
        task?.cancel()
    }
}

private struct InvalidFeatureFlagsConfig: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct ExposureKey: Hashable, Sendable {
    let bucketingID: String
    let key: String
    let value: FlagValue
}

private final class ConfigWriter: Sendable {
    private let store: any KeyValueStore
    private let cacheScope: String?
    private let queue = DispatchQueue(label: "com.heirloomlogic.featureflags.config-writer")
    private let state = Mutex<(staged: FeatureFlagsConfig?, lastPersisted: FeatureFlagsConfig?)>(
        (nil, nil)
    )

    init(_ store: any KeyValueStore, cacheScope: String?) {
        self.store = store
        self.cacheScope = cacheScope
    }

    func stage(_ config: FeatureFlagsConfig) {
        state.withLock { $0.staged = config }
    }

    func isPersisted(_ config: FeatureFlagsConfig) -> Bool {
        state.withLock { $0.lastPersisted == config && $0.staged == nil }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                while let config = state.withLock({ $0.staged.take() }) {
                    let envelope = CachedFeatureFlagsConfig(cacheScope: cacheScope, config: config)
                    guard store.setValue(envelope, for: .featureFlagsConfigV3) else {
                        state.withLock {
                            if $0.staged == nil {
                                $0.staged = config
                            }
                        }
                        break
                    }
                    state.withLock { $0.lastPersisted = config }
                }
                continuation.resume()
            }
        }
    }
}

struct FetchTimedOut: Error, LocalizedError, CustomStringConvertible {
    let timeout: Duration
    var description: String { "Feature-flags fetch timed out after \(timeout)" }
    var errorDescription: String? { description }
}
#endif
