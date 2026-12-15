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

    /// Creates a review-prompt controller hydrated from `store`.
    ///
    /// - Parameters:
    ///   - store: Key-value store persisting ``ReviewPromptHistory``.
    ///   - configuration: Throttling thresholds (defaults to ``ReviewPromptConfiguration/default``).
    ///   - storageKey: Storage key used inside `store`.
    ///   - appVersion: Closure returning the current marketing version string.
    ///   - now: Clock source used for cooldowns and recorded timestamps.
    public convenience init(
        store: any KeyValueStore,
        configuration: ReviewPromptConfiguration = .default,
        storageKey: KVKey<ReviewPromptHistory> = .reviewPromptHistory,
        appVersion: @escaping @MainActor () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            store: store,
            configuration: configuration,
            storageKey: storageKey,
            appVersion: appVersion,
            now: now,
            isSupported: Self.isSupported,
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    internal init(
        store: any KeyValueStore,
        configuration: ReviewPromptConfiguration = .default,
        storageKey: KVKey<ReviewPromptHistory> = .reviewPromptHistory,
        appVersion: @escaping @MainActor () -> String = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        },
        now: @escaping @Sendable () -> Date = { Date() },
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
        self.platformSupported = isSupported
        self.sleep = sleep
        self.history = ReviewPromptHistory()
        hydrateFromStore()
    }

    /// Records an app launch, initializing `firstLaunchAt` on launch #1, and
    /// persists the updated history.
    public func recordLaunch() {
        rehydrateIfStoreWasUnreadable()
        guard !isStoreUnreadable else { return }
        let (nextLaunchCount, overflowed) = history.launchCount.addingReportingOverflow(1)
        history.launchCount = overflowed ? .max : nextLaunchCount
        if history.firstLaunchAt == nil {
            history.firstLaunchAt = now()
        }
        persistHistory()
    }

    /// Records `count` positive engagement events and optionally queues a
    /// review prompt if all eligibility conditions are satisfied.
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
        rehydrateIfStoreWasUnreadable()
        guard !isStoreUnreadable else { return false }
        let (nextTotal, overflowTotal) = history.positiveEventCount.addingReportingOverflow(count)
        history.positiveEventCount = overflowTotal ? .max : nextTotal
        let (nextSince, overflowSince) = history.positiveEventsSinceLastPrompt
            .addingReportingOverflow(count)
        history.positiveEventsSinceLastPrompt = overflowSince ? .max : nextSince
        persistHistory()
        guard shouldRequest else { return false }
        return requestReviewIfEligible()
    }

    /// Records a paywall presentation or interaction, cancelling any queued
    /// prompt and suppressing review prompts for
    /// ``ReviewPromptConfiguration/paywallCooldown``.
    public func recordPaywallInteraction() {
        pendingPromptID = nil
        rehydrateIfStoreWasUnreadable()
        guard !isStoreUnreadable else { return }
        history.lastPaywallInteractionAt = now()
        persistHistory()
    }

    /// Records a user-facing or operation error, cancelling any queued prompt
    /// and suppressing review prompts for
    /// ``ReviewPromptConfiguration/errorCooldown``.
    public func recordError() {
        pendingPromptID = nil
        rehydrateIfStoreWasUnreadable()
        guard !isStoreUnreadable else { return }
        history.lastErrorAt = now()
        persistHistory()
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
        rehydrateIfStoreWasUnreadable()
        guard !isStoreUnreadable else { return .storeUnreadable }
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
    public func reset() {
        pendingPromptID = nil
        isSuppressedForSession = false
        isStoreUnreadable = false
        history = ReviewPromptHistory()
        _ = store.removeValue(for: storageKey)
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
        pendingPromptID = nil
        history = updated
        return true
    }

    func presentPendingPromptWhenActive(
        currentPhase: @MainActor () -> ReviewScenePhase,
        waitForActivation: @MainActor () async -> Bool,
        requestReview: @MainActor () -> Void
    ) async -> Bool {
        guard requestReviewIfEligible(), let promptID = pendingPromptID else {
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
                    guard consumePendingPrompt(id: promptID) else {
                        return false
                    }
                    requestReview()
                    return true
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

    private func rehydrateIfStoreWasUnreadable() {
        guard isStoreUnreadable else { return }
        hydrateFromStore()
    }

    private func hydrateFromStore() {
        switch store.lookup(storageKey) {
        case .found(let decoded):
            history = decoded
            isStoreUnreadable = false
        case .missing:
            history = ReviewPromptHistory()
            isStoreUnreadable = false
        case .undecodable:
            reviewPromptLogger.warning(
                "Corrupt review prompt history for key '\(storageKey.name)'; resetting to empty."
            )
            history = ReviewPromptHistory()
            isStoreUnreadable = false
        case .unreadable:
            reviewPromptLogger.notice(
                "Review prompt store unreadable for key '\(storageKey.name)'; failing closed without overwriting."
            )
            isStoreUnreadable = true
        }
    }

    private func persistHistory() {
        if !store.setValue(history, for: storageKey) {
            if case .unreadable = store.lookup(storageKey) {
                isStoreUnreadable = true
                reviewPromptLogger.notice(
                    "Review prompt history store became unreadable for key '\(storageKey.name)'."
                )
            }
        }
    }
}
#endif
