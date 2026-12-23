//
//  AnalyticsClient.swift
//  Analytics
//

public import Foundation
public import KeyValueStorage
import Synchronization
#if canImport(Observation)
public import Observation
#endif

/// Main-actor analytics client driving an ``AnalyticsService`` without
/// requiring a Redux store.
///
/// Serializes queued calls off the main actor via a bounded FIFO queue (1,000
/// `track` cap, 1,000 `identify`/`alias` cap, un-droppable `reset`), optionally
/// persists opt-out consent in a ``/KeyValueStorage/KeyValueStore``, manages
/// screen-stack tracking, and computes incremental profile property diffs.
#if canImport(Observation)
@Observable
#endif
@MainActor
public final class AnalyticsClient {
    /// Stable per-instance identifier for SwiftUI screen-tracking transitions.
    let instanceID = UUID()

    /// Whether analytics tracking is currently opted out.
    public private(set) var isOptedOut: Bool
    /// Most recently viewed or active screen name, if any.
    public private(set) var currentScreen: String?
    /// Most recently identified user ID while opted in, or `nil`.
    public private(set) var lastIdentifiedUserID: String?

    private var lastIdentifiedProperties: [String: AnalyticsValue] = [:]
    private var lastConfirmedUserID: String?
    private var lastConfirmedProperties: [String: AnalyticsValue] = [:]
    private var identityResetGeneration: UInt64 = 0

    private let service: any AnalyticsService
    private let preferences: (any KeyValueStore)?
    private let optedOutKey: KVKey<Bool>
    private let onConsentChange: (@Sendable (Bool) async -> Void)?

    private var pending = ServiceCallQueue()
    private var isDraining = false
    private var workerTask: Task<Void, Never>?
    private var retiringWorker: (id: UInt64, task: Task<Void, Never>)?
    private var retiringWorkerSeq: UInt64 = 0
    private var consentInflight = 0
    private var lastConsentTask: Task<Void, Never>?
    private var runningGrant: (id: UInt64, seq: UInt64, task: Task<Void, Never>)?
    private var grantSeq: UInt64 = 0
    private var runningReset: (id: UInt64, seq: UInt64, task: Task<Void, Never>)?
    private var resetSeq: UInt64 = 0

    private struct ActiveScreen {
        let id: UUID
        var name: String
    }

    private static var maxScreenStackDepth: Int { 64 }

    private var enqueuedCallSeq: UInt64 = 0
    private var runningCallSeq: UInt64?
    private var enqueuedConsentSeq: UInt64 = 0
    private var completedConsentSeq: UInt64 = 0
    private var unconfirmedIdentifySeq: UInt64?
    private var needsIdentityResync = false
    private var screenStack: [ActiveScreen] = []
    private var unstackedScreen: String?
    private var didSeedUnstackedScreen = false
    private var hasMoreRecentUnstackedScreen = false
    private var generation: UInt64 = 0
    private var flushWaiters: [UUID: FlushWaiter] = [:]
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var serviceFlushTasks: [UUID: Task<Void, Never>] = [:]
    private var serviceFlushFinishers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    private let trackedTasks = Mutex<[UUID: Task<Void, Never>]>([:])

    private static var maxFlushTimeout: Duration { .seconds(31_536_000) }

    var queuedCallCount: Int { pending.count }
    var parkedFlushWaiterCount: Int { flushWaiters.count }

    /// Creates an analytics client.
    ///
    /// - Parameters:
    ///   - service: Backend implementation conforming to ``AnalyticsService``.
    ///   - preferences: Optional key-value store persisting opt-out consent.
    ///   - optedOutKey: Key used inside `preferences` when provided.
    ///   - initialOptedOut: Initial opt-out state used when `preferences` is `nil`
    ///     or has no persisted value.
    ///   - onConsentChange: Optional hook invoked on consent transitions.
    public init(
        service: any AnalyticsService,
        preferences: (any KeyValueStore)? = nil,
        optedOutKey: KVKey<Bool> = KVKey("analytics.optedOut"),
        initialOptedOut: Bool = false,
        onConsentChange: (@Sendable (Bool) async -> Void)? = nil
    ) {
        self.service = service
        self.preferences = preferences
        self.optedOutKey = optedOutKey
        self.isOptedOut = preferences?.value(optedOutKey) ?? initialOptedOut
        self.onConsentChange = onConsentChange
    }

    deinit {
        let tasks = trackedTasks.withLock { slot -> [Task<Void, Never>] in
            let all = Array(slot.values)
            slot.removeAll()
            return all
        }
        for task in tasks {
            task.cancel()
        }
    }

    // MARK: - Tracking & Screen Lifecycle

    /// Tracks `event` unless opted out, enriching missing `"screen"` metadata
    /// with ``currentScreen``.
    public func track(_ event: AnalyticsEvent) {
        guard !isOptedOut else { return }
        enqueueTrack(enrich(event, currentScreen: currentScreen))
    }

    /// Convenience helper tracking an event by name and properties.
    public func track(_ name: String, properties: [String: AnalyticsValue] = [:]) {
        track(AnalyticsEvent(name, properties))
    }

    /// Updates ``currentScreen`` and tracks a `"screen_view"` event unless opted out.
    public func screenView(_ name: String, properties: [String: AnalyticsValue] = [:]) {
        didSeedUnstackedScreen = true
        unstackedScreen = name
        hasMoreRecentUnstackedScreen = true
        currentScreen = name
        guard !isOptedOut else { return }
        var enriched = properties
        enriched["screen"] = .string(name)
        enqueueTrack(AnalyticsEvent("screen_view", enriched))
    }

    /// Pushes or updates a mounted screen entry on the active screen stack and
    /// tracks a `"screen_view"` event when it is topmost.
    public func screenEntered(id: UUID, _ name: String, properties: [String: AnalyticsValue] = [:]) {
        if !didSeedUnstackedScreen {
            didSeedUnstackedScreen = true
            unstackedScreen = currentScreen
        }
        let isTopmost: Bool
        if let existingIndex = screenStack.lastIndex(where: { $0.id == id }) {
            screenStack[existingIndex].name = name
            isTopmost = existingIndex == screenStack.count - 1
        } else {
            if screenStack.count >= Self.maxScreenStackDepth {
                screenStack.removeFirst(screenStack.count - Self.maxScreenStackDepth + 1)
            }
            screenStack.append(ActiveScreen(id: id, name: name))
            isTopmost = true
        }
        guard isTopmost else { return }
        hasMoreRecentUnstackedScreen = false
        currentScreen = name
        guard !isOptedOut else { return }
        var enriched = properties
        enriched["screen"] = .string(name)
        enqueueTrack(AnalyticsEvent("screen_view", enriched))
    }

    /// Pops `id` from the active screen stack, restoring ``currentScreen`` to
    /// the underlying screen when the exited entry was topmost.
    public func screenExited(id: UUID) {
        if !didSeedUnstackedScreen {
            didSeedUnstackedScreen = true
            unstackedScreen = currentScreen
        }
        guard let index = screenStack.lastIndex(where: { $0.id == id }) else { return }
        let wasTopmost = index == screenStack.count - 1
        screenStack.remove(at: index)
        if wasTopmost && !hasMoreRecentUnstackedScreen {
            currentScreen = screenStack.last?.name ?? unstackedScreen
        }
    }

    // MARK: - Identity & Consent

    /// Identifies `userID` with `properties` unless opted out or `userID` is blank.
    public func identify(userID: String, properties: [String: AnalyticsValue] = [:]) {
        guard !isOptedOut, Self.normalizedUserID(userID) != nil else { return }
        lastIdentifiedUserID = userID
        lastIdentifiedProperties = properties
        enqueueIdentify(userID: userID, properties: properties)
    }

    /// Synchronizes `identity`, sending incremental property diffs (with
    /// ``AnalyticsValue/null`` for removed keys) when the user ID matches
    /// ``lastIdentifiedUserID``, full properties when switching users, or
    /// calling ``reset()`` when `identity.userID` becomes `nil` or blank.
    public func syncIdentity(_ identity: AnalyticsIdentity) {
        guard !isOptedOut else { return }
        guard let userID = Self.normalizedUserID(identity.userID) else {
            unconfirmedIdentifySeq = nil
            needsIdentityResync = false
            guard lastIdentifiedUserID != nil else { return }
            reset()
            return
        }

        if userID == lastIdentifiedUserID {
            guard needsIdentityResync || identity.userProperties != lastIdentifiedProperties else {
                return
            }
            var baseline = lastIdentifiedProperties
            if needsIdentityResync, lastConfirmedUserID == userID {
                baseline.merge(lastConfirmedProperties) { current, _ in current }
            }
            let diff = AnalyticsIdentity.propertyDiff(
                from: baseline,
                to: identity.userProperties
            )
            lastIdentifiedProperties = identity.userProperties
            enqueueIdentify(userID: userID, properties: diff)
        } else {
            lastIdentifiedUserID = userID
            lastIdentifiedProperties = identity.userProperties
            enqueueIdentify(userID: userID, properties: identity.userProperties)
        }
    }

    /// Links `previousID` to `newID` unless opted out or `newID` is blank.
    public func alias(newID: String, previousID: String? = nil) {
        guard !isOptedOut, Self.normalizedUserID(newID) != nil else { return }
        let normalizedPrevious = Self.normalizedUserID(previousID)
        let service = self.service
        enqueue(.identity) { await service.alias(newID: newID, previousID: normalizedPrevious) }
    }

    /// Clears local identity tracking and queues `service.reset()`.
    public func reset() {
        lastIdentifiedUserID = nil
        lastIdentifiedProperties = [:]
        lastConfirmedUserID = nil
        lastConfirmedProperties = [:]
        identityResetGeneration &+= 1
        unconfirmedIdentifySeq = nil
        needsIdentityResync = false
        let service = self.service
        enqueue(.reset) { await service.reset() }
    }

    /// Updates opt-out consent, persisting to `preferences` if configured.
    ///
    /// - Returns: `true` if the preference persisted (or no `preferences` store
    ///   was configured); `false` if persisting failed, leaving `isOptedOut`
    ///   rolled back to the stored value without queuing consent side effects.
    @discardableResult
    public func setOptedOut(_ optedOut: Bool) -> Bool {
        if let preferences {
            guard preferences.setValue(optedOut, for: optedOutKey) else {
                isOptedOut = preferences.value(optedOutKey) ?? isOptedOut
                return false
            }
        }
        isOptedOut = optedOut
        if optedOut {
            lastIdentifiedUserID = nil
            lastIdentifiedProperties = [:]
            lastConfirmedUserID = nil
            lastConfirmedProperties = [:]
            identityResetGeneration &+= 1
            unconfirmedIdentifySeq = nil
            needsIdentityResync = false
            pending.removeAll { !$0.kind.survivesOptOut }
        }
        let service = self.service
        guard let onConsentChange else {
            if optedOut {
                enqueue(.reset) { await service.reset() }
            } else {
                resumeSatisfiedFlushWaiters()
            }
            return true
        }
        if optedOut {
            enqueueWithdrawal(onConsentChange)
            enqueue(.reset) { await service.reset() }
        } else {
            enqueue(.consentGrant) { await onConsentChange(false) }
        }
        return true
    }

    // MARK: - Flush & Cancellation

    /// Waits until every queued service call and consent hook has completed,
    /// then drains `service.flush()`.
    public func flush() async {
        let startGeneration = generation
        _ = await drainInflight(timeout: nil, expectedGeneration: startGeneration)
        guard generation == startGeneration, !Task.isCancelled else { return }
        _ = await runServiceFlush(timeout: nil, expectedGeneration: startGeneration)
    }

    /// As ``flush()``, returning `false` if `timeout` elapses or the caller cancels.
    @discardableResult
    public func flush(timeout: Duration) async -> Bool {
        let startGeneration = generation
        let bounded = min(max(.zero, timeout), Self.maxFlushTimeout)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: bounded)
        guard await drainInflight(timeout: bounded, expectedGeneration: startGeneration) else {
            return false
        }
        let remaining = clock.now.duration(to: deadline)
        guard generation == startGeneration, remaining > .zero, !Task.isCancelled else {
            return false
        }
        return await runServiceFlush(timeout: remaining, expectedGeneration: startGeneration)
    }

    /// Cancels running worker and consent-grant tasks while allowing queued
    /// privacy withdrawals and resets to drain in order.
    public func cancel() {
        generation &+= 1
        if let oldWorker = workerTask {
            oldWorker.cancel()
            workerTask = nil
            let previousRetiring = retiringWorker?.task
            retiringWorkerSeq &+= 1
            let wid = retiringWorkerSeq
            let taskID = UUID()
            let drainOld = Task { @concurrent [weak self] in
                await previousRetiring?.value
                await oldWorker.value
                await self?.retiringWorkerCompleted(id: wid, trackedID: taskID)
            }
            trackTask(drainOld, id: taskID)
            retiringWorker = (id: wid, task: drainOld)
        }
        runningGrant?.task.cancel()
        isDraining = false
        runningCallSeq = nil
        if unconfirmedIdentifySeq != nil {
            unconfirmedIdentifySeq = nil
            needsIdentityResync = true
        }
        pending.removeAll { !$0.kind.survivesOptOut }
        for task in timeoutTasks.values { task.cancel() }
        timeoutTasks.removeAll()
        for task in serviceFlushTasks.values { task.cancel() }
        serviceFlushTasks.removeAll()
        for finisher in serviceFlushFinishers.values { finisher.finish() }
        serviceFlushFinishers.removeAll()
        let waiters = flushWaiters
        flushWaiters.removeAll()
        for waiter in waiters.values {
            waiter.continuation.resume()
        }
        if !pending.isEmpty {
            startWorkerIfIdle()
        }
    }

    // MARK: - Helpers

    nonisolated private func trackTask(_ task: Task<Void, Never>, id: UUID) {
        trackedTasks.withLock { $0[id] = task }
    }

    nonisolated private func untrackTask(id: UUID) {
        _ = trackedTasks.withLock { $0.removeValue(forKey: id) }
    }

    private static func normalizedUserID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        for byte in raw.utf8 {
            if byte > 0x20 && byte < 0x7F {
                return raw
            }
            if byte >= 0x80 {
                return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
            }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
    }

    private func enrich(_ event: AnalyticsEvent, currentScreen: String?) -> AnalyticsEvent {
        guard let currentScreen, event.properties["screen"] == nil else {
            return event
        }
        var enriched = event
        enriched.properties["screen"] = .string(currentScreen)
        return enriched
    }

    private func enqueueTrack(_ event: AnalyticsEvent) {
        let service = self.service
        enqueue(.track) { await service.track(event) }
    }

    private func enqueueIdentify(userID: String, properties: [String: AnalyticsValue]) {
        let service = self.service
        enqueuedCallSeq &+= 1
        let seq = enqueuedCallSeq
        let resetGen = identityResetGeneration
        unconfirmedIdentifySeq = seq
        needsIdentityResync = false
        enqueue(.identity, sequence: seq) { [weak self] in
            await service.identify(userID: userID, properties: properties)
            guard !Task.isCancelled else { return }
            await self?.confirmIdentify(
                sequence: seq,
                userID: userID,
                properties: properties,
                resetGeneration: resetGen
            )
        }
    }

    private func confirmIdentify(
        sequence seq: UInt64,
        userID: String,
        properties: [String: AnalyticsValue],
        resetGeneration: UInt64
    ) {
        if unconfirmedIdentifySeq == seq {
            unconfirmedIdentifySeq = nil
        }
        guard resetGeneration == identityResetGeneration else { return }
        if lastConfirmedUserID != userID {
            lastConfirmedUserID = userID
            lastConfirmedProperties = [:]
        }
        for (key, value) in properties {
            if value.isNull {
                lastConfirmedProperties.removeValue(forKey: key)
            } else {
                lastConfirmedProperties[key] = value
            }
        }
    }

    @discardableResult
    private func enqueue(
        _ kind: ServiceCallKind,
        sequence: UInt64? = nil,
        _ work: @escaping @Sendable () async -> Void
    ) -> UInt64 {
        let seq =
            sequence
            ?? {
                enqueuedCallSeq &+= 1
                return enqueuedCallSeq
            }()
        if let evicted = pending.append(QueuedServiceCall(kind: kind, sequence: seq, work: work)) {
            if evicted.sequence == unconfirmedIdentifySeq {
                unconfirmedIdentifySeq = nil
                needsIdentityResync = true
            } else if evicted.kind == .identity, lastIdentifiedUserID != nil {
                needsIdentityResync = true
            }
        }
        resumeSatisfiedFlushWaiters()
        startWorkerIfIdle()
        return seq
    }

    private func startWorkerIfIdle() {
        guard !isDraining else { return }
        isDraining = true
        let expectedGeneration = generation
        let taskID = UUID()
        let task = Task { @concurrent [weak self] in
            defer { self?.untrackTask(id: taskID) }
            while !Task.isCancelled {
                guard let self else { return }
                switch await self.nextStep(generation: expectedGeneration) {
                case .wait(let hook):
                    await hook.value
                case .run(let call):
                    guard !Task.isCancelled else { return }
                    await call.work()
                case .retire:
                    return
                }
            }
        }
        trackTask(task, id: taskID)
        workerTask = task
    }

    private enum WorkerStep {
        case wait(Task<Void, Never>)
        case run(QueuedServiceCall)
        case retire
    }

    private func nextStep(generation expectedGeneration: UInt64) -> WorkerStep {
        guard expectedGeneration == generation, !Task.isCancelled else { return .retire }
        runningCallSeq = nil
        if !pending.isEmpty {
            if let retiring = retiringWorker?.task {
                resumeSatisfiedFlushWaiters()
                return .wait(retiring)
            }
            if let hook = lastConsentTask {
                resumeSatisfiedFlushWaiters()
                return .wait(hook)
            }
            if let grant = runningGrant?.task {
                resumeSatisfiedFlushWaiters()
                return .wait(grant)
            }
            if let reset = runningReset?.task {
                resumeSatisfiedFlushWaiters()
                return .wait(reset)
            }
        }
        if let call = pending.popFirst() {
            if call.kind == .consentGrant {
                grantSeq &+= 1
                let gid = grantSeq
                let callSeq = call.sequence
                let taskID = UUID()
                let grant = Task { @concurrent [weak self] in
                    if !Task.isCancelled {
                        await call.work()
                    }
                    await self?.grantCompleted(id: gid, trackedID: taskID)
                }
                trackTask(grant, id: taskID)
                runningGrant = (id: gid, seq: callSeq, task: grant)
                resumeSatisfiedFlushWaiters()
                return .wait(grant)
            }
            if call.kind == .reset {
                resetSeq &+= 1
                let rid = resetSeq
                let callSeq = call.sequence
                let taskID = UUID()
                let resetTask = Task { @concurrent [weak self] in
                    await call.work()
                    await self?.resetCompleted(id: rid, trackedID: taskID)
                }
                trackTask(resetTask, id: taskID)
                runningReset = (id: rid, seq: callSeq, task: resetTask)
                resumeSatisfiedFlushWaiters()
                return .wait(resetTask)
            }
            runningCallSeq = call.sequence
            resumeSatisfiedFlushWaiters()
            return .run(call)
        }
        isDraining = false
        workerTask = nil
        resumeSatisfiedFlushWaiters()
        return .retire
    }

    private func retiringWorkerCompleted(id: UInt64, trackedID: UUID) {
        untrackTask(id: trackedID)
        if retiringWorker?.id == id {
            retiringWorker = nil
        }
        resumeSatisfiedFlushWaiters()
    }

    private func grantCompleted(id: UInt64, trackedID: UUID) {
        untrackTask(id: trackedID)
        if runningGrant?.id == id {
            runningGrant = nil
        }
        resumeSatisfiedFlushWaiters()
    }

    private func resetCompleted(id: UInt64, trackedID: UUID) {
        untrackTask(id: trackedID)
        if runningReset?.id == id {
            runningReset = nil
        }
        resumeSatisfiedFlushWaiters()
    }

    private func enqueueWithdrawal(_ hook: @escaping @Sendable (Bool) async -> Void) {
        consentInflight += 1
        enqueuedConsentSeq &+= 1
        let seq = enqueuedConsentSeq
        let previous = lastConsentTask
        let grant = runningGrant?.task
        let taskID = UUID()
        let task = Task { @concurrent [weak self] in
            await previous?.value
            await grant?.value
            await hook(true)
            await self?.consentCompleted(seq: seq, trackedID: taskID)
        }
        trackTask(task, id: taskID)
        lastConsentTask = task
    }

    private func consentCompleted(seq: UInt64, trackedID: UUID) {
        untrackTask(id: trackedID)
        completedConsentSeq = max(completedConsentSeq, seq)
        consentInflight -= 1
        if consentInflight == 0 {
            lastConsentTask = nil
        }
        resumeSatisfiedFlushWaiters()
    }

    private struct FlushWaiter {
        let targetCallSeq: UInt64
        let targetConsentSeq: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private func hasSatisfied(targetCallSeq: UInt64, targetConsentSeq: UInt64) -> Bool {
        let callsSatisfied =
            (runningCallSeq.map { $0 > targetCallSeq } ?? true)
            && (runningGrant.map { $0.seq > targetCallSeq } ?? true)
            && (runningReset.map { $0.seq > targetCallSeq } ?? true)
            && (pending.firstSequence.map { $0 > targetCallSeq } ?? true)
        let consentsSatisfied = completedConsentSeq >= targetConsentSeq
        return callsSatisfied && consentsSatisfied
    }

    private func resumeSatisfiedFlushWaiters() {
        guard !flushWaiters.isEmpty else { return }
        let satisfiedIDs = flushWaiters.compactMap { id, waiter in
            hasSatisfied(targetCallSeq: waiter.targetCallSeq, targetConsentSeq: waiter.targetConsentSeq)
                ? id : nil
        }
        for id in satisfiedIDs {
            resumeWaiter(id)
        }
    }

    private func drainInflight(timeout: Duration?, expectedGeneration: UInt64) async -> Bool {
        let targetCallSeq = enqueuedCallSeq
        let targetConsentSeq = enqueuedConsentSeq
        if hasSatisfied(targetCallSeq: targetCallSeq, targetConsentSeq: targetConsentSeq) {
            return !Task.isCancelled && generation == expectedGeneration
        }
        guard !Task.isCancelled, generation == expectedGeneration else { return false }
        if let timeout, timeout <= .zero { return false }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled,
                    generation == expectedGeneration,
                    !hasSatisfied(targetCallSeq: targetCallSeq, targetConsentSeq: targetConsentSeq)
                else {
                    continuation.resume()
                    return
                }
                flushWaiters[id] = FlushWaiter(
                    targetCallSeq: targetCallSeq,
                    targetConsentSeq: targetConsentSeq,
                    continuation: continuation
                )
                if let timeout {
                    let task = Task { @MainActor [weak self] in
                        do {
                            try await Task.sleep(for: timeout)
                            self?.resumeWaiter(id)
                        } catch {
                            // Cancelled when the waiter resumed early.
                        }
                    }
                    trackTask(task, id: id)
                    timeoutTasks[id] = task
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWaiter(id)
            }
        }
        return !Task.isCancelled
            && generation == expectedGeneration
            && hasSatisfied(targetCallSeq: targetCallSeq, targetConsentSeq: targetConsentSeq)
    }

    private func resumeWaiter(_ id: UUID) {
        untrackTask(id: id)
        timeoutTasks.removeValue(forKey: id)?.cancel()
        guard let waiter = flushWaiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume()
    }

    private func runServiceFlush(timeout: Duration?, expectedGeneration: UInt64) async -> Bool {
        guard generation == expectedGeneration, !Task.isCancelled else { return false }
        if let timeout, timeout <= .zero { return false }
        let id = UUID()
        let (winner, finishLine) = AsyncStream<Bool>.makeStream()
        let service = self.service
        let workTask = Task { @concurrent in
            guard !Task.isCancelled else { return }
            await service.flush()
            finishLine.yield(true)
        }
        trackTask(workTask, id: id)
        serviceFlushTasks[id] = workTask
        serviceFlushFinishers[id] = finishLine
        let timerTask: Task<Void, any Error>? = timeout.map { budget in
            Task { @concurrent in
                try await Task.sleep(for: budget)
                finishLine.yield(false)
            }
        }
        defer {
            untrackTask(id: id)
            serviceFlushTasks.removeValue(forKey: id)
            serviceFlushFinishers.removeValue(forKey: id)
            workTask.cancel()
            timerTask?.cancel()
            finishLine.finish()
        }
        let completed = await withTaskCancellationHandler {
            var signals = winner.makeAsyncIterator()
            return await signals.next()
        } onCancel: {
            workTask.cancel()
            timerTask?.cancel()
            finishLine.finish()
        }
        return completed == true && generation == expectedGeneration && !Task.isCancelled
    }
}

// MARK: - Service-call queue

enum ServiceCallKind: Sendable {
    case track
    case identity
    case reset
    case consentGrant

    var isDroppable: Bool { self == .track }
    var isIdentity: Bool { self == .identity }
    var survivesOptOut: Bool { self == .reset }
}

struct QueuedServiceCall: Sendable {
    let kind: ServiceCallKind
    let sequence: UInt64
    let work: @Sendable () async -> Void

    init(
        kind: ServiceCallKind,
        sequence: UInt64 = 0,
        work: @escaping @Sendable () async -> Void
    ) {
        self.kind = kind
        self.sequence = sequence
        self.work = work
    }
}

struct ServiceCallQueue {
    static let droppableCapacity = 1_000
    static let identityCapacity = 1_000

    private var storage: [QueuedServiceCall?] = []
    private var head = 0
    private var liveCount = 0
    private var droppableSearchStart = 0
    private var identitySearchStart = 0
    private(set) var droppableCount = 0
    private(set) var identityCount = 0

    var count: Int { liveCount }
    var isEmpty: Bool { liveCount == 0 }
    var firstSequence: UInt64? {
        head < storage.count ? storage[head]?.sequence : nil
    }

    @discardableResult
    mutating func append(_ call: QueuedServiceCall) -> QueuedServiceCall? {
        if call.kind == .reset,
            let tailIndex = lastLiveIndex(),
            let previous = storage[tailIndex],
            previous.kind == .reset
        {
            storage[tailIndex] = QueuedServiceCall(
                kind: .reset,
                sequence: previous.sequence,
                work: call.work
            )
            return nil
        }
        var evicted: QueuedServiceCall?
        if call.kind.isDroppable {
            if droppableCount >= Self.droppableCapacity {
                evicted = dropOldest(.track)
            }
            droppableCount += 1
        } else if call.kind.isIdentity {
            if identityCount >= Self.identityCapacity {
                evicted = dropOldest(.identity)
            }
            identityCount += 1
        }
        storage.append(call)
        liveCount += 1
        return evicted
    }

    mutating func popFirst() -> QueuedServiceCall? {
        while head < storage.count {
            let candidate = storage[head]
            storage[head] = nil
            head += 1
            if let call = candidate {
                liveCount -= 1
                if call.kind.isDroppable {
                    droppableCount -= 1
                } else if call.kind.isIdentity {
                    identityCount -= 1
                }
                while head < storage.count, storage[head] == nil {
                    head += 1
                }
                if head == storage.count {
                    storage.removeAll()
                    head = 0
                    droppableSearchStart = 0
                    identitySearchStart = 0
                } else {
                    droppableSearchStart = max(droppableSearchStart, head)
                    identitySearchStart = max(identitySearchStart, head)
                    compactIfNeeded()
                }
                return call
            }
        }
        storage.removeAll()
        head = 0
        droppableSearchStart = 0
        identitySearchStart = 0
        return nil
    }

    mutating func removeAll(where shouldRemove: (QueuedServiceCall) -> Bool) {
        var compacted: [QueuedServiceCall?] = []
        var nextDroppableCount = 0
        var nextIdentityCount = 0
        for case .some(let call) in storage[head...] where !shouldRemove(call) {
            if call.kind == .reset, let previous = compacted.last ?? nil, previous.kind == .reset {
                compacted[compacted.count - 1] = QueuedServiceCall(
                    kind: .reset,
                    sequence: previous.sequence,
                    work: call.work
                )
                continue
            }
            compacted.append(call)
            if call.kind.isDroppable {
                nextDroppableCount += 1
            } else if call.kind.isIdentity {
                nextIdentityCount += 1
            }
        }
        storage = compacted
        head = 0
        droppableSearchStart = 0
        identitySearchStart = 0
        liveCount = compacted.count
        droppableCount = nextDroppableCount
        identityCount = nextIdentityCount
    }

    private mutating func dropOldest(_ kind: ServiceCallKind) -> QueuedServiceCall? {
        var index = max(head, kind.isDroppable ? droppableSearchStart : identitySearchStart)
        while index < storage.count {
            guard let call = storage[index], call.kind == kind else {
                index += 1
                continue
            }
            storage[index] = nil
            liveCount -= 1
            if kind.isDroppable {
                droppableCount -= 1
                droppableSearchStart = index + 1
            } else {
                identityCount -= 1
                identitySearchStart = index + 1
            }
            if index == head {
                head += 1
                while head < storage.count, storage[head] == nil {
                    head += 1
                }
                droppableSearchStart = max(droppableSearchStart, head)
                identitySearchStart = max(identitySearchStart, head)
            }
            compactIfNeeded()
            return call
        }
        return nil
    }

    private mutating func compactIfNeeded() {
        guard storage.count > 64, storage.count > liveCount * 2 else { return }
        var compacted: [QueuedServiceCall?] = []
        compacted.reserveCapacity(liveCount)
        for case .some(let call) in storage[head...] {
            compacted.append(call)
        }
        storage = compacted
        head = 0
        droppableSearchStart = 0
        identitySearchStart = 0
    }

    private func lastLiveIndex() -> Int? {
        var index = storage.count - 1
        while index >= head {
            if storage[index] != nil {
                return index
            }
            index -= 1
        }
        return nil
    }
}
