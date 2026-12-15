//
//  PaywallController.swift
//  PaywallCore
//

#if canImport(Observation)
public import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
internal import HeirloomSupport
public import KeyValueStorage
public import Observation
import Synchronization

#if !os(watchOS) && canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

private let paywallControllerLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "paywall")

/// Observable controller that drives a ``PaywallService`` without requiring a
/// Redux store.
///
/// Manages cache hydration, idempotent live ``PaywallService/customerInfoStream()``
/// observation, generational supersession between reads, restores, and stream
/// events, sheet presentation state, and subscription management deep links.
@Observable
@MainActor
public final class PaywallController {
    /// Current entitlement snapshot.
    public private(set) var snapshot: EntitlementSnapshot
    /// `true` while a refresh or restore request is in flight.
    public private(set) var isLoading = false
    /// Human-readable description of the most recent failed refresh or restore, or `nil`.
    public private(set) var error: String?
    /// Reason supplied when a paywall presentation was requested. Non-`nil` while presented.
    public var requestedReason: String?

    /// `true` when the active entitlement grants pro access.
    public var isPro: Bool { snapshot.isPro }
    /// `true` when the user owns a permanent/lifetime license.
    public var hasPermanentLicense: Bool { snapshot.hasPermanentLicense }
    /// `true` when the active subscription is in a billing grace period.
    public var isInBillingGracePeriod: Bool { snapshot.isInBillingGracePeriod }
    /// Lifecycle state of the user's free trial, if any.
    public var trial: TrialStatus { snapshot.trial }
    /// `true` when the user holds a paid subscription or permanent license
    /// (excludes an active unpaid or introductory free trial).
    public var isPaid: Bool { snapshot.isPaid }
    /// `true` when the user is entitled via subscription, permanent license, or
    /// an active free trial.
    public var isGateSatisfied: Bool { snapshot.isGateSatisfied }
    /// `true` while a paywall presentation is requested (`requestedReason != nil`).
    public var isPresented: Bool { requestedReason != nil }

    private let service: any PaywallService
    private let openURL: @MainActor (URL) async -> Void
    private let requests = PaywallRequestGeneration()
    private let tasks = PaywallTaskRegistry()

    /// Creates a paywall controller backed by `service`.
    ///
    /// - Parameters:
    ///   - service: Live or resilient paywall service.
    ///   - initialSnapshot: Initial entitlement state before hydration or live reads complete.
    ///   - openURL: Custom URL opener for subscription management; defaults to system URL opening.
    public init(
        service: any PaywallService,
        initialSnapshot: EntitlementSnapshot = .free,
        openURL: (@MainActor (URL) async -> Void)? = nil
    ) {
        self.service = service
        self.snapshot = initialSnapshot
        self.openURL = openURL ?? Self.defaultOpenURL
    }

    /// Creates a paywall controller hydrated synchronously from a
    /// ``/KeyValueStorage/SecureKeyValueStore`` populated by ``ResilientPaywallService``.
    public convenience init(
        service: any PaywallService,
        hydratedFrom store: any SecureKeyValueStore,
        maxCacheAge: Duration = .seconds(72 * 3600),
        now: Date = Date(),
        openURL: (@MainActor (URL) async -> Void)? = nil
    ) {
        let initial =
            ResilientPaywallService.cachedSnapshot(
                from: store,
                maxCacheAge: maxCacheAge,
                now: now
            ) ?? .free
        self.init(service: service, initialSnapshot: initial, openURL: openURL)
    }

    deinit {
        tasks.cancelAll()
    }

    /// Starts observing ``PaywallService/customerInfoStream()`` if not already
    /// observing. Calling this multiple times while active is a no-op.
    public func startObserving() {
        guard !requests.isObservingStream else { return }
        let service = self.service
        let requests = self.requests
        let streamID = requests.beginStream()
        let task = Task { [weak self] in
            for await nextSnapshot in service.customerInfoStream() {
                if Task.isCancelled { break }
                await MainActor.run {
                    guard let self, !Task.isCancelled, requests.isCurrentStream(streamID) else {
                        return
                    }
                    if nextSnapshot.source == .live {
                        requests.acceptStreamUpdate()
                    }
                    self.applyStreamSnapshot(nextSnapshot)
                }
                if Task.isCancelled { break }
            }
            await MainActor.run {
                _ = requests.endStream(streamID)
                self?.tasks.clearStreamTask(matching: streamID)
            }
        }
        tasks.setStreamTask(task, id: streamID)
    }

    /// Stops observing the live entitlement stream.
    public func stopObserving() {
        requests.endActiveStream()
        tasks.cancelStreamTask()
    }

    /// Requests a live entitlement refresh, cancelling any earlier in-flight
    /// refresh without disturbing an active restore or newer live stream update.
    public func refresh() async {
        isLoading = true
        error = nil
        let generation = requests.beginRead()
        let service = self.service
        let operationTask = Task {
            try await service.customerInfo()
        }
        tasks.setRefreshTask(operationTask, generation: generation)
        await runTrackedOperation(generation: generation, operationTask: operationTask)
        tasks.clearRefreshTask(matching: generation)
    }

    /// Restores previously completed purchases through `service`.
    public func restore() async {
        isLoading = true
        error = nil
        let generation = requests.beginRestore()
        let service = self.service
        let operationTask = Task {
            try await service.restorePurchases()
        }
        tasks.setRestoreTask(operationTask, generation: generation)
        await runTrackedOperation(generation: generation, operationTask: operationTask)
        tasks.clearRestoreTask(matching: generation)
    }

    /// Requests presentation of the paywall UI for `reason`.
    public func request(reason: String) {
        requestedReason = reason
    }

    /// Dismisses the paywall presentation if currently presented and triggers a
    /// background refresh to pick up any completed out-of-band changes.
    public func dismiss() {
        guard requestedReason != nil else { return }
        requestedReason = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refresh()
        }
        tasks.setDismissRefreshTask(task)
    }

    /// Opens the platform subscription management sheet/URL.
    public func openManageSubscriptions() async {
        guard !Task.isCancelled else { return }
        await openURL(URL(static: "itms-apps://apps.apple.com/account/subscriptions"))
    }

    /// Cancels in-flight tasks, clears the service's persisted cache, and resets
    /// controller state back to ``EntitlementSnapshot/free``.
    public func reset() {
        tasks.cancelAll()
        requests.reset()
        snapshot = .free
        isLoading = false
        error = nil
        requestedReason = nil
        _ = service.clearCache()
    }

    // MARK: - Internals

    private func runTrackedOperation(
        generation: UUID,
        operationTask: Task<EntitlementSnapshot, any Error>
    ) async {
        await withTaskCancellationHandler {
            guard requests.isLive(generation) else {
                operationTask.cancel()
                return
            }
            guard !Task.isCancelled else {
                operationTask.cancel()
                handleCancellation(for: generation)
                return
            }
            do {
                let resolved = try await operationTask.value
                guard requests.isLive(generation) else { return }
                if Task.isCancelled || requests.isOutranked(generation) {
                    handleCancellation(for: generation)
                } else {
                    requests.end(generation)
                    applyResolvedSnapshot(resolved)
                }
            } catch {
                let isCancellation =
                    Task.isCancelled
                    || (error as? EntitlementReadError) == .superseded
                    || error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                guard requests.isLive(generation) else { return }
                if isCancellation {
                    handleCancellation(for: generation)
                } else {
                    requests.endWithFailure(generation)
                    requests.failCurrentRead()
                    isLoading = requests.isLoading
                    self.error = error.localizedDescription
                }
            }
        } onCancel: {
            operationTask.cancel()
            Task { @MainActor [weak self] in
                self?.handleCancellation(for: generation)
            }
        }
    }

    private func handleCancellation(for generation: UUID) {
        guard requests.end(generation) else { return }
        isLoading = requests.isLoading
    }

    private func applyStreamSnapshot(_ nextSnapshot: EntitlementSnapshot) {
        if nextSnapshot.source == .cacheSeed {
            guard !requests.hasResolved else { return }
            snapshot = nextSnapshot
            return
        }
        applyResolvedSnapshot(nextSnapshot)
    }

    private func applyResolvedSnapshot(_ nextSnapshot: EntitlementSnapshot) {
        requests.acceptResult()
        snapshot = nextSnapshot
        isLoading = requests.isLoading
        error = nil
    }

    private static func defaultOpenURL(_ url: URL) async {
        #if os(watchOS)
        paywallControllerLogger.notice("System URL opening for subscriptions is unavailable on watchOS.")
        #elseif canImport(UIKit)
        let selector = NSSelectorFromString("sharedApplication")
        guard
            UIApplication.responds(to: selector),
            let application = UIApplication.perform(selector)?.takeUnretainedValue() as? UIApplication
        else { return }
        _ = await application.open(url)
        #elseif canImport(AppKit)
        _ = NSWorkspace.shared.open(url)
        #else
        _ = url
        #endif
    }
}

private final class PaywallTaskRegistry: Sendable {
    private struct State {
        var streamTask: (id: UUID, task: Task<Void, Never>)?
        var refreshTask: (generation: UUID, task: Task<EntitlementSnapshot, any Error>)?
        var restoreTasks: [UUID: Task<EntitlementSnapshot, any Error>] = [:]
        var dismissRefreshTask: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func setStreamTask(_ task: Task<Void, Never>, id: UUID) {
        let previous = state.withLock { state -> Task<Void, Never>? in
            let prev = state.streamTask?.task
            state.streamTask = (id, task)
            return prev
        }
        previous?.cancel()
    }

    func clearStreamTask(matching id: UUID) {
        state.withLock { state in
            if state.streamTask?.id == id {
                state.streamTask = nil
            }
        }
    }

    func cancelStreamTask() {
        let existing = state.withLock { state -> Task<Void, Never>? in
            let task = state.streamTask?.task
            state.streamTask = nil
            return task
        }
        existing?.cancel()
    }

    func setRefreshTask(_ task: Task<EntitlementSnapshot, any Error>, generation: UUID) {
        let previous = state.withLock { state -> Task<EntitlementSnapshot, any Error>? in
            let prev = state.refreshTask?.task
            state.refreshTask = (generation, task)
            return prev
        }
        previous?.cancel()
    }

    func clearRefreshTask(matching generation: UUID) {
        state.withLock { state in
            if state.refreshTask?.generation == generation {
                state.refreshTask = nil
            }
        }
    }

    func setRestoreTask(_ task: Task<EntitlementSnapshot, any Error>, generation: UUID) {
        state.withLock { state in
            state.restoreTasks[generation] = task
        }
    }

    func clearRestoreTask(matching generation: UUID) {
        _ = state.withLock { state in
            state.restoreTasks.removeValue(forKey: generation)
        }
    }

    func setDismissRefreshTask(_ task: Task<Void, Never>) {
        let previous = state.withLock { state -> Task<Void, Never>? in
            let prev = state.dismissRefreshTask
            state.dismissRefreshTask = task
            return prev
        }
        previous?.cancel()
    }

    private typealias CancelledTasks = (
        stream: Task<Void, Never>?,
        refresh: Task<EntitlementSnapshot, any Error>?,
        restores: [Task<EntitlementSnapshot, any Error>],
        dismissRefresh: Task<Void, Never>?
    )

    func cancelAll() {
        let tasksToCancel = state.withLock { state -> CancelledTasks in
            let stream = state.streamTask?.task
            state.streamTask = nil
            let refresh = state.refreshTask?.task
            state.refreshTask = nil
            let restores = Array(state.restoreTasks.values)
            state.restoreTasks.removeAll()
            let dismissRefresh = state.dismissRefreshTask
            state.dismissRefreshTask = nil
            return (stream, refresh, restores, dismissRefresh)
        }
        tasksToCancel.stream?.cancel()
        tasksToCancel.refresh?.cancel()
        for task in tasksToCancel.restores {
            task.cancel()
        }
        tasksToCancel.dismissRefresh?.cancel()
    }
}

@MainActor
private final class PaywallRequestGeneration {
    private var currentRead: UUID?
    private var restores: [UUID: Restore] = [:]
    private var activeStreamID: UUID?
    private var pendingRestoreFailures = 0
    private(set) var hasResolved = false

    private struct Restore {
        var holdsSpinner = true
        var isOutranked = false
    }

    var isLoading: Bool { currentRead != nil || restores.values.contains { $0.holdsSpinner } }
    var isObservingStream: Bool { activeStreamID != nil }

    func beginStream() -> UUID {
        let id = UUID()
        activeStreamID = id
        return id
    }

    func isCurrentStream(_ id: UUID) -> Bool {
        activeStreamID == id
    }

    @discardableResult
    func endStream(_ id: UUID) -> Bool {
        guard activeStreamID == id else { return false }
        activeStreamID = nil
        return true
    }

    func endActiveStream() {
        activeStreamID = nil
    }

    func reset() {
        currentRead = nil
        restores.removeAll()
        activeStreamID = nil
        pendingRestoreFailures = 0
        hasResolved = false
    }

    func failCurrentRead() {
        if pendingRestoreFailures > 0 {
            pendingRestoreFailures -= 1
            return
        }
        currentRead = nil
    }

    func endWithFailure(_ id: UUID) {
        if restores.removeValue(forKey: id) != nil {
            pendingRestoreFailures += 1
            return
        }
        if id == currentRead {
            currentRead = nil
        }
    }

    func beginRead() -> UUID {
        let id = UUID()
        currentRead = id
        return id
    }

    func beginRestore() -> UUID {
        let id = UUID()
        restores[id] = Restore()
        return id
    }

    func isLive(_ id: UUID) -> Bool {
        id == currentRead || restores[id] != nil
    }

    func isOutranked(_ id: UUID) -> Bool {
        restores[id]?.isOutranked == true
    }

    @discardableResult
    func end(_ id: UUID) -> Bool {
        if restores.removeValue(forKey: id) != nil { return true }
        if id == currentRead {
            currentRead = nil
            return true
        }
        return false
    }

    func acceptResult() {
        currentRead = nil
        hasResolved = true
        for id in restores.keys { restores[id]?.holdsSpinner = false }
    }

    func acceptStreamUpdate() {
        for id in restores.keys { restores[id]?.isOutranked = true }
    }
}
#endif
