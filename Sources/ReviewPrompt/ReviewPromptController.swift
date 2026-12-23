//
//  ReviewPromptController.swift
//  ReviewPrompt
//
//  Observable controller tracking launch counts, positive engagement events,
//  cooldowns, and safe StoreKit review request scheduling.
//

#if canImport(Observation)
public import Foundation
internal import HeirloomSupport
public import KeyValueStorage
public import Observation

private let reviewPromptLogger = KitLogger(
    subsystem: "com.heirloomlogic.core",
    category: "reviewPrompt"
)

/// Observable controller that persists review-prompt history in a
/// ``/KeyValueStorage/KeyValueStore``, enforces throttling rules, and schedules
/// StoreKit review requests safely across SwiftUI scene transitions.
@Observable
@MainActor
public final class ReviewPromptController {
    let instanceID = UUID()

    /// Policy thresholds enforced by this controller.
    public let configuration: ReviewPromptConfiguration
    /// Current persisted telemetry and prompt history.
    public private(set) var history: ReviewPromptHistory
    /// Identifier of a queued review prompt awaiting an active settled scene,
    /// or `nil` when no prompt is queued.
    public private(set) var pendingPromptID: UUID?
    /// `true` when prompting has been suppressed for the current session.
    public private(set) var isSuppressedForSession = false
    /// When `false`, ``eligibility()`` returns ``ReviewPromptEligibility/disabled``
    /// and no prompt is queued or presented. Launches, active days, and events
    /// are still recorded. Unlike ``suppressForSession()``, this survives
    /// ``reset()``. Setting it to `false` cancels a queued prompt.
    public var isEnabled: Bool {
        didSet {
            if !isEnabled {
                pendingPromptID = nil
            }
        }
    }

    /// `true` when a review prompt has been queued via ``requestReviewIfEligible()``
    /// and is awaiting scene settlement.
    public var hasPendingPrompt: Bool { pendingPromptID != nil }
    /// `true` when ``eligibility()`` currently returns ``ReviewPromptEligibility/eligible``.
    public var isEligible: Bool { eligibility().isEligible }

    /// `true` on platforms where StoreKit's `requestReview` API is supported
    /// (`iOS`, `iPadOS`, `Mac Catalyst`, `macOS`, `visionOS`).
    public static var isSupported: Bool {
        #if os(iOS) || os(macOS) || os(visionOS)
        true
        #else
        false
        #endif
    }

    private let store: any KeyValueStore
    private let storageKey: KVKey<ReviewPromptHistory>
    private let appVersion: @MainActor () -> String
    private let now: @Sendable () -> Date
    private let platformSupported: Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private var isStoreUnreadable = false
    private var hasPendingReset = false
    private var pendingPaywallInteractionAt: Date?
    private var pendingErrorAt: Date?

    private var hasPendingCooldowns: Bool { pendingPaywallInteractionAt != nil || pendingErrorAt != nil }

    /// Creates a review-prompt controller hydrated from `store`.
    ///
    /// - Parameters:
    ///   - store: Key-value store persisting ``ReviewPromptHistory``.
    ///   - configuration: Throttling thresholds (defaults to ``ReviewPromptConfiguration/default``).
    ///   - storageKey: Storage key used inside `store`.
    ///   - appVersion: Closure returning the current marketing version string.
    ///   - now: Clock source used for cooldowns and recorded timestamps.
    ///   - isEnabled: Initial value of ``isEnabled``.
    public convenience init(
        store: any KeyValueStore,
        configuration: ReviewPromptConfiguration = .default,
        storageKey: KVKey<ReviewPromptHistory> = .reviewPromptHistory,
        appVersion: @escaping @MainActor () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        },
        now: @escaping @Sendable () -> Date = { Date() },
        isEnabled: Bool = true
    ) {
        self.init(
            store: store,
            configuration: configuration,
            storageKey: storageKey,
            appVersion: appVersion,
            now: now,
            isEnabled: isEnabled,
            isSupported: Self.isSupported,
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    /// Creates a review-prompt controller with an explicit platform-support
    /// flag and settle-delay sleeper, for deterministic tests on any platform.
    ///
    /// Pair it with ``presentPendingPrompt(canPresent:requestReview:)`` to
    /// check prompt consumption and persistence without StoreKit UI.
    ///
    /// - Parameters:
    ///   - store: Key-value store persisting ``ReviewPromptHistory``.
    ///   - configuration: Throttling thresholds (defaults to ``ReviewPromptConfiguration/default``).
    ///   - storageKey: Storage key used inside `store`.
    ///   - appVersion: Closure returning the current marketing version string.
    ///   - now: Clock source used for cooldowns and recorded timestamps.
    ///   - isEnabled: Initial value of ``isEnabled``.
    ///   - isSupported: Whether review requests are treated as supported.
    ///   - sleep: Sleeper used for ``ReviewPromptConfiguration/presentationDelay``.
    public init(
        store: any KeyValueStore,
        configuration: ReviewPromptConfiguration = .default,
        storageKey: KVKey<ReviewPromptHistory> = .reviewPromptHistory,
        appVersion: @escaping @MainActor () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        },
        now: @escaping @Sendable () -> Date = { Date() },
        isEnabled: Bool = true,
        isSupported: Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.store = store
        self.configuration = configuration
        self.storageKey = storageKey
        self.appVersion = appVersion
        self.now = now
        self.isEnabled = isEnabled
        self.platformSupported = isSupported
        self.sleep = sleep
        self.history = ReviewPromptHistory()
        hydrateFromStore()
    }

    /// Records an app launch, initializing `firstLaunchAt` on launch #1, and
    /// persists the updated history. Leaves ``history`` unchanged when the
    /// backing store rejects the write.
    public func recordLaunch() {
        reconcileStoreState()
        guard !isStoreUnreadable, !hasPendingReset else { return }
        var updated = history
        let (nextLaunchCount, overflowed) = updated.launchCount.addingReportingOverflow(1)
        updated.launchCount = overflowed ? .max : nextLaunchCount
        if updated.firstLaunchAt == nil {
            updated.firstLaunchAt = now()
        }
        _ = persistUpdatedHistory(updated)
    }

    /// Records activity on the current local calendar day so
    /// ``ReviewPromptConfiguration/minimumActiveDays`` can count distinct days
    /// of use in long-running apps. Also initializes `firstLaunchAt` when unset
    /// so active-day-only apps can satisfy `minimumTimeSinceFirstLaunch`. Call
    /// it on launch and whenever the app becomes active; repeat calls on the
    /// same day do not write to the store.
    ///
    /// Does nothing while the store is unreadable or a reset is still pending.
    /// A failed write leaves the day unrecorded so a later call retries it.
    ///
    /// - Parameter timeZone: Time zone defining the calendar day.
    /// - Returns: `true` only when a new day was recorded and persisted.
    @discardableResult
    public func recordActiveDay(in timeZone: TimeZone = .current) -> Bool {
        reconcileStoreState()
        guard !isStoreUnreadable, !hasPendingReset else { return false }
        let timestamp = now()
        var updated = history
        guard updated.recordActiveDay(ReviewPromptHistory.dayStamp(for: timestamp, in: timeZone)) else {
            return false
        }
        if updated.firstLaunchAt == nil {
            updated.firstLaunchAt = timestamp
        }
        return persistUpdatedHistory(updated)
    }

    /// Records `count` positive engagement events and optionally queues a
    /// review prompt if all eligibility conditions are satisfied.
    ///
    /// Leaves ``history`` unchanged and returns `false` without queuing a
    /// prompt when the backing store rejects the write.
    ///
    /// - Parameters:
    ///   - count: Number of positive events to add (non-positive values are ignored).
    ///   - shouldRequest: When `true`, calls ``requestReviewIfEligible()`` after persisting.
    /// - Returns: `true` if `shouldRequest` was `true` and a prompt was queued.
    @discardableResult
    public func recordPositiveEvent(
        count: Int = 1,
        requestReviewIfEligible shouldRequest: Bool = false
    ) -> Bool {
        guard count > 0 else { return false }
        reconcileStoreState()
        guard !isStoreUnreadable, !hasPendingReset else { return false }
        var updated = history
        let (nextTotal, overflowTotal) = updated.positiveEventCount.addingReportingOverflow(count)
        updated.positiveEventCount = overflowTotal ? .max : nextTotal
        let (nextSince, overflowSince) = updated.positiveEventsSinceLastPrompt
            .addingReportingOverflow(count)
        updated.positiveEventsSinceLastPrompt = overflowSince ? .max : nextSince
        guard persistUpdatedHistory(updated) else { return false }
        guard shouldRequest else { return false }
        return requestReviewIfEligible()
    }

    /// Records a paywall presentation or interaction, cancelling any queued
    /// prompt and suppressing review prompts for
    /// ``ReviewPromptConfiguration/paywallCooldown``.
    public func recordPaywallInteraction() {
        recordCooldown(
            historyKeyPath: \.lastPaywallInteractionAt,
            pendingKeyPath: \.pendingPaywallInteractionAt
        )
    }

    /// Records a user-facing or operation error, cancelling any queued prompt
    /// and suppressing review prompts for
    /// ``ReviewPromptConfiguration/errorCooldown``.
    public func recordError() {
        recordCooldown(
            historyKeyPath: \.lastErrorAt,
            pendingKeyPath: \.pendingErrorAt
        )
    }

    /// Suppresses prompting for the current in-memory session and cancels any
    /// queued prompt without modifying persisted history.
    public func suppressForSession() {
        isSuppressedForSession = true
        pendingPromptID = nil
    }

    /// Cancels a queued prompt that has not yet been handed off to StoreKit.
    public func cancelPendingPrompt() {
        pendingPromptID = nil
    }

    /// Evaluates whether all platform, store, session, launch, engagement, and
    /// cooldown rules currently permit requesting a review.
    public func eligibility() -> ReviewPromptEligibility {
        guard platformSupported else { return .unsupportedPlatform }
        guard isEnabled else { return .disabled }
        reconcileStoreState()
        guard !isStoreUnreadable, !hasPendingReset else { return .storeUnreadable }
        guard !isSuppressedForSession else { return .suppressedForSession }
        return history.evaluate(
            configuration: configuration,
            appVersion: appVersion(),
            now: now()
        )
    }

    /// Queues a review prompt for presentation by `.reviewPrompt(controller:)`
    /// (or an imperative `requestReviewIfEligible(in:)` call) when eligible.
    ///
    /// - Returns: `true` if a prompt is queued, `false` otherwise.
    @discardableResult
    public func requestReviewIfEligible() -> Bool {
        guard eligibility().isEligible else {
            pendingPromptID = nil
            return false
        }
        if pendingPromptID == nil {
            pendingPromptID = UUID()
        }
        return true
    }

    /// Resets persisted history and in-memory session/pending state.
    /// ``isEnabled`` is left unchanged.
    public func reset() {
        pendingPromptID = nil
        isSuppressedForSession = false
        clearPendingCooldowns()
        history = ReviewPromptHistory()
        if store.removeValue(for: storageKey) {
            hasPendingReset = false
            isStoreUnreadable = false
        } else {
            hasPendingReset = true
            isStoreUnreadable = true
        }
    }

    // MARK: - Presentation

    /// Presents the queued prompt immediately: re-checks eligibility and
    /// `canPresent`, records the prompt date in the store, then calls
    /// `requestReview`.
    ///
    /// Use it from tests (with the `isSupported:sleep:` initializer) or from
    /// custom presentation code that has already waited for a settled, active
    /// scene. If `canPresent` returns `false`, the queued prompt is cancelled
    /// and nothing is recorded.
    ///
    /// - Parameters:
    ///   - canPresent: Optional readiness check, such as "no modal is showing".
    ///   - requestReview: Action that asks StoreKit for a review.
    /// - Returns: `true` if the prompt was recorded and `requestReview` was called.
    @discardableResult
    public func presentPendingPrompt(
        canPresent: (@MainActor () -> Bool)? = nil,
        requestReview: @MainActor () -> Void
    ) -> Bool {
        guard let promptID = pendingPromptID else { return false }
        guard canPresent?() ?? true else {
            clearPendingPromptIfMatching(promptID)
            return false
        }
        guard consumePendingPrompt(id: promptID) else { return false }
        requestReview()
        return true
    }

    // MARK: - Internal Presentation Coordination

    func consumePendingPrompt(id: UUID) -> Bool {
        guard pendingPromptID == id else { return false }
        guard eligibility().isEligible else {
            pendingPromptID = nil
            return false
        }
        // Fail closed if the store became unreadable after init so we never
        // present repeatedly without persisting promptDates.
        if case .unreadable = store.lookup(storageKey) {
            isStoreUnreadable = true
            pendingPromptID = nil
            return false
        }
        var updated = history
        updated.recordPrompt(at: now(), appVersion: appVersion())
        guard store.setValue(updated, for: storageKey) else {
            if case .unreadable = store.lookup(storageKey) {
                isStoreUnreadable = true
            }
            pendingPromptID = nil
            return false
        }
        clearPendingCooldowns()
        pendingPromptID = nil
        history = updated
        return true
    }

    /// Waits out ``ReviewPromptConfiguration/presentationDelay`` for the prompt
    /// `promptID`, then presents it if the scene is still active and
    /// `canPresent` still allows it. `canPresent` is checked before and after
    /// the delay; a `false` result cancels the prompt without recording it.
    func presentScheduledPrompt(
        id promptID: UUID,
        phaseAfterDelay: @MainActor () -> ReviewScenePhase,
        canPresent: (@MainActor () -> Bool)?,
        requestReview: @MainActor () -> Void
    ) async -> Bool {
        guard pendingPromptID == promptID else { return false }
        guard canPresent?() ?? true else {
            clearPendingPromptIfMatching(promptID)
            return false
        }
        if configuration.presentationDelay > .zero {
            do {
                try await sleep(configuration.presentationDelay)
            } catch {
                return false
            }
        }
        guard !Task.isCancelled, pendingPromptID == promptID, phaseAfterDelay() == .active else {
            return false
        }
        return presentPendingPrompt(canPresent: canPresent, requestReview: requestReview)
    }

    func presentPendingPromptWhenActive(
        currentPhase: @MainActor () -> ReviewScenePhase,
        waitForActivation: @MainActor () async -> Bool,
        canPresent: (@MainActor () -> Bool)? = nil,
        requestReview: @MainActor () -> Void
    ) async -> Bool {
        guard requestReviewIfEligible(), let promptID = pendingPromptID else {
            return false
        }
        guard canPresent?() ?? true else {
            clearPendingPromptIfMatching(promptID)
            return false
        }

        for _ in 0..<8 {
            guard !Task.isCancelled, pendingPromptID == promptID else {
                clearPendingPromptIfMatching(promptID)
                return false
            }

            switch currentPhase() {
            case .background:
                clearPendingPromptIfMatching(promptID)
                return false
            case .inactive:
                let activated = await waitForActivation()
                guard activated, !Task.isCancelled, pendingPromptID == promptID else {
                    clearPendingPromptIfMatching(promptID)
                    return false
                }
            case .active:
                if configuration.presentationDelay > .zero {
                    do {
                        try await sleep(configuration.presentationDelay)
                    } catch {
                        clearPendingPromptIfMatching(promptID)
                        return false
                    }
                }
                guard !Task.isCancelled, pendingPromptID == promptID else {
                    clearPendingPromptIfMatching(promptID)
                    return false
                }
                switch currentPhase() {
                case .background:
                    clearPendingPromptIfMatching(promptID)
                    return false
                case .inactive:
                    // Scene dipped into `.inactive` (e.g. sheet transition) during settle delay.
                    continue
                case .active:
                    return presentPendingPrompt(canPresent: canPresent, requestReview: requestReview)
                }
            }
        }

        clearPendingPromptIfMatching(promptID)
        return false
    }

    private func clearPendingPromptIfMatching(_ promptID: UUID) {
        if pendingPromptID == promptID {
            pendingPromptID = nil
        }
    }

    private func reconcileStoreState() {
        if hasPendingReset {
            flushPendingReset()
            return
        }
        if isStoreUnreadable {
            hydrateFromStore()
            return
        }
        if hasPendingCooldowns {
            _ = persistHistory()
        }
    }

    private func flushPendingReset() {
        let targetHistory = ReviewPromptHistory(
            lastPaywallInteractionAt: pendingPaywallInteractionAt,
            lastErrorAt: pendingErrorAt
        )
        let succeeded =
            if hasPendingCooldowns {
                store.setValue(targetHistory, for: storageKey)
            } else {
                store.removeValue(for: storageKey)
            }
        guard succeeded else {
            isStoreUnreadable = true
            return
        }
        history = targetHistory
        hasPendingReset = false
        clearPendingCooldowns()
        isStoreUnreadable = false
    }

    private func hydrateFromStore() {
        var resolvedHistory: ReviewPromptHistory
        switch store.lookup(storageKey) {
        case .found(let decoded):
            resolvedHistory = decoded
        case .missing:
            resolvedHistory = ReviewPromptHistory()
        case .undecodable:
            reviewPromptLogger.warning(
                "Corrupt review prompt history for key '\(storageKey.name)'; resetting to empty."
            )
            resolvedHistory = ReviewPromptHistory()
        case .unreadable:
            reviewPromptLogger.notice(
                "Review prompt store unreadable for key '\(storageKey.name)'; failing closed without overwriting."
            )
            isStoreUnreadable = true
            return
        }

        let changed = mergePendingCooldowns(into: &resolvedHistory)
        history = resolvedHistory
        isStoreUnreadable = false
        if changed {
            _ = persistHistory()
        } else {
            clearPendingCooldowns()
        }
    }

    private func recordCooldown(
        historyKeyPath: WritableKeyPath<ReviewPromptHistory, Date?>,
        pendingKeyPath: ReferenceWritableKeyPath<ReviewPromptController, Date?>
    ) {
        pendingPromptID = nil
        reconcileStoreState()
        let timestamp = now()
        history[keyPath: historyKeyPath] = Self.latestDate(
            history[keyPath: historyKeyPath],
            timestamp
        )
        if isStoreUnreadable || hasPendingReset || !persistHistory() {
            self[keyPath: pendingKeyPath] = Self.latestDate(self[keyPath: pendingKeyPath], timestamp)
        }
    }

    private func mergePendingCooldowns(into target: inout ReviewPromptHistory) -> Bool {
        let paywallChanged = Self.mergeTimestamp(
            pendingPaywallInteractionAt,
            into: &target.lastPaywallInteractionAt
        )
        let errorChanged = Self.mergeTimestamp(pendingErrorAt, into: &target.lastErrorAt)
        return paywallChanged || errorChanged
    }

    private static func mergeTimestamp(_ pending: Date?, into current: inout Date?) -> Bool {
        guard let pending else { return false }
        let merged = latestDate(current, pending)
        guard merged != current else { return false }
        current = merged
        return true
    }

    private func clearPendingCooldowns() {
        pendingPaywallInteractionAt = nil
        pendingErrorAt = nil
    }

    private static func latestDate(_ left: Date?, _ right: Date?) -> Date? {
        switch (left, right) {
        case (let lhs?, let rhs?):
            max(lhs, rhs)
        case (let lhs?, nil):
            lhs
        case (nil, let rhs?):
            rhs
        case (nil, nil):
            nil
        }
    }

    @discardableResult
    private func persistUpdatedHistory(_ updated: ReviewPromptHistory) -> Bool {
        guard store.setValue(updated, for: storageKey) else {
            if case .unreadable = store.lookup(storageKey) {
                isStoreUnreadable = true
                reviewPromptLogger.notice(
                    "Review prompt history store became unreadable for key '\(storageKey.name)'."
                )
            }
            return false
        }
        history = updated
        clearPendingCooldowns()
        return true
    }

    @discardableResult
    private func persistHistory() -> Bool {
        if store.setValue(history, for: storageKey) {
            clearPendingCooldowns()
            return true
        }
        if case .unreadable = store.lookup(storageKey) {
            isStoreUnreadable = true
            reviewPromptLogger.notice(
                "Review prompt history store became unreadable for key '\(storageKey.name)'."
            )
        }
        return false
    }
}
#endif
