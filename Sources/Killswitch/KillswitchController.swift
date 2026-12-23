//
//  KillswitchController.swift
//  Killswitch
//
//  Observable controller managing remote killswitch fetches, cache hydration,
//  and update URL opening without a Redux store.
//

#if canImport(Observation)
import Dispatch
public import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
internal import HeirloomSupport
public import Observation
import Synchronization

#if !os(watchOS) && canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Observable controller that fetches and evaluates a remote killswitch
/// configuration against the current app version.
@Observable
@MainActor
public final class KillswitchController {
    /// Current evaluated killswitch verdict.
    public private(set) var verdict: KillswitchVerdict
    /// Timestamp of the last successful network fetch, or `nil`.
    public private(set) var lastFetchedAt: Date?
    /// Summary of the most recent failed fetch, or `nil`.
    public private(set) var lastFetchError: String?
    /// `true` while a network fetch is in flight.
    public private(set) var isFetching = false

    /// `true` when the verdict is `.blocked` and has an update URL that can be
    /// opened by the configured URL handler or platform opener.
    public var canOpenUpdateURL: Bool {
        resolvedOpenableUpdateURL != nil
    }

    private var resolvedOpenableUpdateURL: URL? {
        hasCustomURLOpener
            ? verdict.openableUpdateURL
            : verdict.defaultPlatformOpenableUpdateURL
    }

    private let service: KillswitchService
    private let appVersion: @MainActor () -> String
    private let openURL: @MainActor (URL) async -> Void
    private let hasCustomURLOpener: Bool
    private let now: @Sendable () -> Date
    var monotonicNow: @MainActor () -> ContinuousClock.Instant = { .now }
    private var lastFetchedMonotonic: (wallDate: Date, instant: ContinuousClock.Instant)?
    private let fetchGeneration = FetchGeneration()
    private let cacheWriter = CacheWriter()
    private let taskTracker = ActiveFetchTracker()
    let failureLog = FetchFailureLog(channel: "Killswitch", category: "killswitch")

    /// Creates a killswitch controller.
    ///
    /// - Parameters:
    ///   - service: Service fetching and caching remote killswitch configs.
    ///   - appVersion: Closure returning the app's version string.
    ///   - hydrateFromCache: Synchronously evaluates any cached config at init
    ///     so previously-blocked versions stay blocked on cold launch.
    ///   - now: Clock source for cache-freshness checks and `lastFetchedAt`.
    ///   - openURL: Custom handler for opening update URLs; defaults to the platform opener.
    public init(
        service: KillswitchService,
        appVersion: @escaping @MainActor () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        },
        hydrateFromCache: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() },
        openURL: (@MainActor (URL) async -> Void)? = nil
    ) {
        self.service = service
        self.appVersion = appVersion
        self.now = now
        self.openURL = openURL ?? Self.defaultOpenURL
        self.hasCustomURLOpener = openURL != nil
        if hydrateFromCache, let cached = service.loadCached(), cached.version == 1 {
            self.verdict = KillswitchVerdict.evaluate(cached, against: appVersion())
        } else {
            self.verdict = .unknown
        }
    }

    deinit {
        fetchGeneration.clear()
        taskTracker.cancel()
    }

    /// Evaluates the cached config if fresh, or fetches a fresh config from the
    /// network when expired or when `force` is `true`.
    public func fetch(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if !force {
            guard !isFetching else { return }
            let cacheAge = lastFetchedAt.map { now().timeIntervalSince($0) }
            let isMonotonicFresh: Bool
            if let recorded = lastFetchedMonotonic, recorded.wallDate == lastFetchedAt {
                let elapsed = recorded.instant.duration(to: monotonicNow())
                isMonotonicFresh = elapsed >= .zero && elapsed < service.cacheLifetime
            } else {
                isMonotonicFresh = true
            }
            if let cacheAge, cacheAge >= 0, cacheAge < service.cacheLifetime.timeInterval,
                isMonotonicFresh,
                let cached = service.loadCached(), cached.version == 1
            {
                verdict = KillswitchVerdict.evaluate(cached, against: appVersion())
                lastFetchError = nil
                return
            }
        }

        isFetching = true
        let currentVersion = appVersion()
        let previewedCache: Bool
        if verdict == .unknown, let preview = service.loadCached(), preview.version == 1 {
            verdict = KillswitchVerdict.evaluate(preview, against: currentVersion)
            lastFetchError = nil
            previewedCache = true
        } else {
            previewedCache = false
        }

        let token = UUID()
        fetchGeneration.set(token)
        let service = self.service
        let fetchGeneration = self.fetchGeneration
        let cacheWriter = self.cacheWriter

        let workTask = Task<Void, Never> { @MainActor [weak self] in
            do {
                let config = try await Self.boundedFetch(from: service)
                guard config.version == 1 else {
                    throw UnsupportedKillswitchConfigVersion(version: config.version)
                }
                guard let self, !Task.isCancelled, fetchGeneration.isCurrent(token) else {
                    if let self, fetchGeneration.clearIfCurrent(token) {
                        self.isFetching = false
                    }
                    return
                }
                self.failureLog.succeeded()
                guard
                    await cacheWriter.save(
                        config,
                        token: token,
                        generation: fetchGeneration,
                        using: service.saveCached
                    )
                else {
                    if fetchGeneration.clearIfCurrent(token) {
                        self.isFetching = false
                    }
                    return
                }
                guard !Task.isCancelled, fetchGeneration.clearIfCurrent(token) else { return }
                self.verdict = KillswitchVerdict.evaluate(config, against: currentVersion)
                self.lastFetchError = nil
                let fetchedAt = self.now()
                self.lastFetchedAt = fetchedAt
                self.lastFetchedMonotonic = (wallDate: fetchedAt, instant: self.monotonicNow())
                self.isFetching = false
            } catch let error
                where error is CancellationError
                || (error as? URLError)?.code == .cancelled
                || Task.isCancelled
            {
                guard let self, fetchGeneration.clearIfCurrent(token) else { return }
                self.isFetching = false
            } catch {
                guard let self, fetchGeneration.isCurrent(token) else { return }
                if !previewedCache,
                    let cached = service.loadCached(),
                    cached.version == 1
                {
                    self.verdict = KillswitchVerdict.evaluate(cached, against: currentVersion)
                }
                self.failureLog.failed(error, endpoint: service.endpoint)
                if fetchGeneration.clearIfCurrent(token) {
                    self.lastFetchError = FetchFailureLog.summary(of: error)
                    self.isFetching = false
                }
            }
        }
        taskTracker.replace(with: workTask, token: token)

        await withTaskCancellationHandler {
            await workTask.value
            taskTracker.clearIfCurrent(token)
        } onCancel: {
            workTask.cancel()
            Task { @MainActor [weak self] in
                guard let self, fetchGeneration.clearIfCurrent(token) else { return }
                self.isFetching = false
            }
        }
    }

    /// Cancels any active fetch and clears in-flight state.
    public func cancel() {
        fetchGeneration.clear()
        taskTracker.cancel()
        isFetching = false
    }

    /// Opens the blocked verdict's update URL if safe and available.
    public func openUpdateURL() async {
        guard !Task.isCancelled, let url = resolvedOpenableUpdateURL else { return }
        await openURL(url)
    }

    private static func defaultOpenURL(_ url: URL) async {
        #if !os(watchOS) && canImport(UIKit)
        let selector = NSSelectorFromString("sharedApplication")
        guard UIApplication.responds(to: selector),
            let application = UIApplication.perform(selector)?
                .takeUnretainedValue() as? UIApplication
        else { return }
        _ = await application.open(url)
        #elseif canImport(AppKit)
        _ = NSWorkspace.shared.open(url)
        #else
        _ = url
        #endif
    }

    nonisolated private static func boundedFetch(
        from service: KillswitchService
    ) async throws -> KillswitchConfig {
        try Task.checkCancellation()
        guard let rawLimit = BoundedResponse.deadline(forTimeout: service.fetchTimeout.timeInterval)
        else {
            let config = try await service.fetch()
            try Task.checkCancellation()
            return config
        }
        let limit = min(rawLimit, .seconds(31_536_000))
        let (outcomes, outcome) = AsyncStream<Result<KillswitchConfig, any Error>>.makeStream()
        let work = Task {
            do {
                try Task.checkCancellation()
                outcome.yield(.success(try await service.fetch()))
            } catch {
                outcome.yield(.failure(error))
            }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            outcome.yield(.failure(URLError(.timedOut)))
        }
        return try await withTaskCancellationHandler {
            defer {
                work.cancel()
                timer.cancel()
                outcome.finish()
            }
            var first = outcomes.makeAsyncIterator()
            guard let result = await first.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            work.cancel()
            timer.cancel()
            outcome.finish()
        }
    }
}

private final class ActiveFetchTracker: Sendable {
    private let current = Mutex<(token: UUID, task: Task<Void, Never>)?>(nil)

    func replace(with task: Task<Void, Never>, token: UUID) {
        let previous = current.withLock { slot -> Task<Void, Never>? in
            let prev = slot?.task
            slot = (token, task)
            return prev
        }
        previous?.cancel()
    }

    func clearIfCurrent(_ token: UUID) {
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

private final class FetchGeneration: Sendable {
    private let active = Mutex<UUID?>(nil)

    func set(_ token: UUID) {
        active.withLock { $0 = token }
    }

    func clear() {
        active.withLock { $0 = nil }
    }

    @discardableResult
    func clearIfCurrent(_ token: UUID) -> Bool {
        active.withLock { active in
            guard active == token else { return false }
            active = nil
            return true
        }
    }

    func isCurrent(_ token: UUID) -> Bool {
        active.withLock { $0 == token }
    }
}

private final class CacheWriter: Sendable {
    private final class CancellationFlag: Sendable {
        private let cancelled = Mutex(false)
        var isCancelled: Bool { cancelled.withLock { $0 } }
        func cancel() { cancelled.withLock { $0 = true } }
    }

    private let queue = DispatchQueue(label: "com.heirloomlogic.killswitch.cache-writer")

    func save(
        _ config: KillswitchConfig,
        token: UUID,
        generation: FetchGeneration,
        using saveCached: @escaping @Sendable (KillswitchConfig) -> Void
    ) async -> Bool {
        guard !Task.isCancelled, generation.isCurrent(token) else { return false }
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !flag.isCancelled, generation.isCurrent(token) else {
                        continuation.resume(returning: false)
                        return
                    }
                    saveCached(config)
                    continuation.resume(returning: true)
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

private struct UnsupportedKillswitchConfigVersion: Error, LocalizedError {
    let version: Int
    var errorDescription: String? { "Unsupported killswitch config version \(version)." }
}
#endif
