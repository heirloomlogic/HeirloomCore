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

package struct RedemptionToken: Hashable, Sendable {
    let rawValue: UInt64
}

package struct PurchaseToken: Hashable, Sendable {
    let rawValue: UInt64
}

package enum ExternalRedemptionOpenOutcome: Sendable, Equatable {
    case opened
    case failedToOpen
    case cancelled
}

package enum OfferCodePresentationResult: Sendable {
    case redeemed(productID: String?, finish: (@Sendable () async -> Void)?)
    case failed(any Error)
}

/// Observable controller that drives a ``PaywallService`` without requiring a
/// Redux store.
///
/// Manages cache hydration, idempotent live ``PaywallService/customerInfoStream()``
/// observation, generational supersession between reads, restores, and stream
/// events, sheet presentation state, offer-code redemption state, and
/// subscription management deep links.
@Observable
@MainActor
public final class PaywallController {
    /// Current entitlement snapshot.
    public private(set) var snapshot: EntitlementSnapshot
    /// `true` while a refresh or restore request is in flight.
    public private(set) var isLoading = false
    /// `true` while an offer-code redemption sheet, post-redemption refresh, or
    /// external redemption URL handoff is active.
    public private(set) var isRedeemingCode = false
    /// `true` while an in-app purchase coordinated with this controller is in flight.
    public private(set) var isPurchasing = false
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
    /// `true` while any refresh, restore, offer-code redemption, or purchase
    /// operation is active on this controller.
    public private(set) var isBusy = false
    /// `true` while a restore operation is still in flight on this controller.
    public private(set) var isRestoring = false
    /// `true` after an external redemption flow (such as a pre-filled App Store
    /// redemption URL) has opened and is awaiting a foreground entitlement
    /// refresh.
    public private(set) var isAwaitingExternalRedemption = false

    /// `true` on platforms that support StoreKit's in-app offer-code redemption
    /// sheet (`iOS`, `iPadOS`, `Mac Catalyst`, `macOS`, `visionOS`).
    public static var isRedeemCodeSupported: Bool {
        #if os(iOS) || os(macOS) || os(visionOS)
        true
        #else
        false
        #endif
    }

    private let service: any PaywallService
    private let cacheRecorder: (any EntitlementCacheRecording)?
    private let openURL: @MainActor (URL) async -> Bool
    package let hasCustomURLOpener: Bool
    private let notificationCenter: NotificationCenter
    private let requests = PaywallRequestGeneration()
    private let tasks = PaywallTaskRegistry()
    private var nextRedemptionToken: UInt64 = 0
    private var activeRedemptionTokens: Set<RedemptionToken> = []
    private struct ActivePurchase {
        let token: PurchaseToken
        let cacheFence: EntitlementCacheFence?
    }

    private var nextPurchaseToken: UInt64 = 0
    private var activePurchase: ActivePurchase?
    private var snapshotObservers: [UUID: @MainActor (EntitlementSnapshot, EntitlementSnapshot) -> Void] = [:]
    private var resetObservers: [UUID: @MainActor () -> Void] = [:]
    #if (os(macOS) && canImport(AppKit)) || ((os(iOS) || os(visionOS)) && canImport(UIKit))
    private var foregroundActivationObserver: ForegroundActivationObserver?
    #endif

    package var configuredProductIDs: Set<String>? {
        (service as? any RedeemableProductIDProvider)?.configuredProductIDs
    }

    /// Creates a paywall controller backed by `service`.
    ///
    /// - Parameters:
    ///   - service: Live or resilient paywall service.
    ///   - initialSnapshot: Initial entitlement state before hydration or live reads complete.
    ///   - openURL: Custom URL opener for subscription management and external redemption;
    ///     defaults to system URL opening.
    public convenience init(
        service: any PaywallService,
        initialSnapshot: EntitlementSnapshot = .free,
        openURL: (@MainActor (URL) async -> Void)? = nil
    ) {
        self.init(
            service: service,
            initialSnapshot: initialSnapshot,
            openURL: Self.adaptVoidURLOpener(openURL),
            notificationCenter: .default
        )
    }

    /// Creates a paywall controller backed by `service` with a custom URL opener
    /// that reports whether opening succeeded.
    ///
    /// - Parameters:
    ///   - service: Live or resilient paywall service.
    ///   - initialSnapshot: Initial entitlement state before hydration or live reads complete.
    ///   - openURL: Custom URL opener returning `true` when the URL opened and
    ///     `false` when opening failed or was declined.
    public convenience init(
        service: any PaywallService,
        initialSnapshot: EntitlementSnapshot = .free,
        openURL: @escaping @MainActor (URL) async -> Bool
    ) {
        self.init(
            service: service,
            initialSnapshot: initialSnapshot,
            openURL: openURL,
            notificationCenter: .default
        )
    }

    internal init(
        service: any PaywallService,
        initialSnapshot: EntitlementSnapshot = .free,
        openURL: (@MainActor (URL) async -> Bool)? = nil,
        notificationCenter: NotificationCenter
    ) {
        self.service = service
        self.cacheRecorder = service as? any EntitlementCacheRecording
        self.snapshot = initialSnapshot
        self.hasCustomURLOpener = openURL != nil
        self.openURL = openURL ?? Self.defaultOpenURL
        self.notificationCenter = notificationCenter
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

    /// Creates a paywall controller hydrated synchronously from a
    /// ``/KeyValueStorage/SecureKeyValueStore`` with a custom `Bool`-returning URL opener.
    public convenience init(
        service: any PaywallService,
        hydratedFrom store: any SecureKeyValueStore,
        maxCacheAge: Duration = .seconds(72 * 3600),
        now: Date = Date(),
        openURL: @escaping @MainActor (URL) async -> Bool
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
    ///
    /// Returns without clearing ``error`` or querying `service` when the current
    /// task is already cancelled.
    public func refresh() async {
        guard !Task.isCancelled else { return }
        clearError()
        let generation = requests.beginRead()
        syncRequestFlags()
        let service = self.service
        let operationTask = Task {
            try await service.customerInfo()
        }
        tasks.setRefreshTask(operationTask, generation: generation)
        await runTrackedOperation(generation: generation, operationTask: operationTask)
        tasks.clearRefreshTask(matching: generation)
    }

    /// Restores previously completed purchases through `service`.
    ///
    /// Returns without clearing ``error`` or starting a restore when the
    /// current task is cancelled or while another restore, an in-app purchase,
    /// or an offer-code redemption is active.
    public func restore() async {
        guard let generation = beginRestoreIfAllowed() else { return }
        await completeRestore(generation: generation)
    }

    /// Synchronously claims restore busy state and launches a restore task,
    /// closing the single-turn `MainActor` window before an `async`
    /// ``restore()`` task begins executing.
    ///
    /// Sets ``isRestoring``, ``isLoading``, and ``isBusy`` to `true` and clears
    /// ``error`` before returning the launched `Task`. Returns `nil` without
    /// clearing ``error`` or starting a restore when the current task is
    /// cancelled or while another restore, an in-app purchase, or an offer-code
    /// redemption is active.
    ///
    /// - Returns: The launched restore task, or `nil` when rejected by
    ///   cancellation or busy-state mutual exclusion.
    @discardableResult
    public func startRestore() -> Task<Void, Never>? {
        guard let generation = beginRestoreIfAllowed() else { return nil }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            await self.completeRestore(generation: generation)
        }
    }

    /// Clears ``error`` without triggering a refresh or restore.
    public func clearError() {
        if error != nil {
            error = nil
        }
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
        _ = await openURL(URL(static: "itms-apps://apps.apple.com/account/subscriptions"))
    }

    /// Opens the App Store offer-code redemption page using ``RedeemCodeURL``
    /// and arms automatic foreground entitlement refresh when opening succeeds.
    ///
    /// Prefer `RedeemCodeButton` or `.redeemCodeSheet(...)` from
    /// `StoreKitPaywall` in SwiftUI UIs so iOS, iPadOS, Mac Catalyst, macOS 15+,
    /// and visionOS present the native in-app StoreKit sheet instead of leaving
    /// the app when no pre-filled `code` is needed.
    ///
    /// - Parameters:
    ///   - appID: Optional numeric App Store Connect Apple ID.
    ///   - code: Optional offer code to pre-fill.
    /// - Returns: `true` if the redemption URL opened and external redemption
    ///   refresh was armed; `false` if cancelled, blocked by an active purchase
    ///   or restore, unsupported, or opening failed.
    @discardableResult
    public func openRedeemCode(appID: String? = nil, code: String? = nil) async -> Bool {
        await openRedeemCodeOutcome(appID: appID, code: code) == .opened
    }

    package func openRedeemCodeOutcome(
        appID: String? = nil,
        code: String? = nil
    ) async -> ExternalRedemptionOpenOutcome {
        guard !Task.isCancelled, !isPurchasing, !isRestoring else { return .cancelled }
        let url = RedeemCodeURL.url(appID: appID, code: code)
        if !hasCustomURLOpener, !Self.isRedeemCodeSupported {
            paywallControllerLogger.notice("Offer code redemption is unavailable on this platform.")
            return .failedToOpen
        }
        let token = beginRedeemingCode()
        defer { endRedeemingCode(token) }
        let opened = await openURL(url)
        guard !Task.isCancelled, activeRedemptionTokens.contains(token) else { return .cancelled }
        guard opened else { return .failedToOpen }
        beginExternalRedemption()
        return .opened
    }

    /// Marks the controller as waiting for an external redemption flow (such as
    /// an App Store redemption link) and observes foreground activation so
    /// entitlements refresh automatically when the user returns.
    public func beginExternalRedemption() {
        isAwaitingExternalRedemption = true
        #if (os(macOS) && canImport(AppKit)) || ((os(iOS) || os(visionOS)) && canImport(UIKit))
        if foregroundActivationObserver == nil {
            foregroundActivationObserver = ForegroundActivationObserver(
                center: notificationCenter,
                controller: self
            )
        }
        #endif
    }

    /// Refreshes entitlements once if an external redemption flow is pending,
    /// clearing the pending state and any foreground activation observer while
    /// keeping ``isRedeemingCode`` `true` until the refresh completes.
    public func refreshIfAwaitingExternalRedemption() async {
        guard isAwaitingExternalRedemption else { return }
        clearExternalRedemptionState()
        let token = beginRedeemingCode()
        defer { endRedeemingCode(token) }
        await refresh()
    }

    package func beginRedeemingCode() -> RedemptionToken {
        nextRedemptionToken &+= 1
        let token = RedemptionToken(rawValue: nextRedemptionToken)
        activeRedemptionTokens.insert(token)
        isRedeemingCode = true
        syncBusyState()
        return token
    }

    @discardableResult
    package func endRedeemingCode(_ token: RedemptionToken) -> Bool {
        let removed = activeRedemptionTokens.remove(token) != nil
        isRedeemingCode = !activeRedemptionTokens.isEmpty
        syncBusyState()
        return removed
    }

    package func beginPurchasing() -> PurchaseToken? {
        guard activePurchase == nil, !isRedeemingCode, !requests.isRestoring else {
            return nil
        }
        clearError()
        nextPurchaseToken &+= 1
        let token = PurchaseToken(rawValue: nextPurchaseToken)
        activePurchase = ActivePurchase(
            token: token,
            cacheFence: cacheRecorder?.captureCacheFence()
        )
        isPurchasing = true
        syncBusyState()
        return token
    }

    @discardableResult
    package func endPurchasing(_ token: PurchaseToken) -> Bool {
        guard activePurchase?.token == token else { return false }
        activePurchase = nil
        isPurchasing = false
        syncBusyState()
        return true
    }

    package func isActivePurchase(_ token: PurchaseToken) -> Bool {
        guard let activePurchase, activePurchase.token == token else { return false }
        guard let cacheFence = activePurchase.cacheFence, let cacheRecorder else { return true }
        return cacheRecorder.isCacheFenceCurrent(cacheFence)
    }

    @discardableResult
    package func applyPurchasedSnapshot(
        _ nextSnapshot: EntitlementSnapshot,
        for token: PurchaseToken? = nil,
        dismissIfUnlocked: Bool = false
    ) -> Bool {
        let fence: EntitlementCacheFence?
        if let token {
            guard let activePurchase, activePurchase.token == token else { return false }
            fence = activePurchase.cacheFence
        } else {
            fence = activePurchase?.cacheFence
        }

        if let cacheRecorder {
            let resolvedFence = fence ?? cacheRecorder.captureCacheFence()
            guard cacheRecorder.recordEntitlement(nextSnapshot, fence: resolvedFence) else {
                return false
            }
        }

        applyResolvedSnapshot(nextSnapshot)
        if dismissIfUnlocked, nextSnapshot.isPaid || nextSnapshot.isPro, requestedReason != nil {
            requestedReason = nil
        }
        return true
    }

    @discardableResult
    package func addSnapshotObserver(
        id: UUID = UUID(),
        _ observer: @escaping @MainActor (EntitlementSnapshot, EntitlementSnapshot) -> Void
    ) -> UUID {
        snapshotObservers[id] = observer
        return id
    }

    package func removeSnapshotObserver(_ id: UUID) {
        snapshotObservers.removeValue(forKey: id)
    }

    @discardableResult
    package func addResetObserver(
        id: UUID = UUID(),
        _ observer: @escaping @MainActor () -> Void
    ) -> UUID {
        resetObservers[id] = observer
        return id
    }

    package func removeResetObserver(_ id: UUID) {
        resetObservers.removeValue(forKey: id)
    }

    package func scheduleRedemptionRefresh(
        beforeRefresh: @escaping @Sendable () async -> Void = {},
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        let token = beginRedeemingCode()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.endRedeemingCode(token)
                onFinished?()
            }
            await beforeRefresh()
            guard let self, !Task.isCancelled else { return }
            await self.refresh()
        }
        tasks.setRedemptionRefreshTask(task)
    }

    package func performOfferCodeRedemption(
        isCancellation: (any Error) -> Bool = { $0 is CancellationError },
        _ present: @MainActor () async throws -> OfferCodePresentationResult
    ) async -> RedeemCodeOutcome {
        guard !Task.isCancelled, !isPurchasing, !isRestoring else { return .cancelled }
        let token = beginRedeemingCode()
        defer { endRedeemingCode(token) }

        let outcome: RedeemCodeOutcome
        let finishTransaction: (@Sendable () async -> Void)?

        do {
            switch try await present() {
            case .redeemed(let productID, let finish):
                outcome = .redeemed(productID: productID)
                finishTransaction = finish
            case .failed(let error):
                if Task.isCancelled || isCancellation(error) {
                    return .cancelled
                }
                outcome = .failed(error)
                finishTransaction = nil
            }
        } catch {
            if Task.isCancelled || isCancellation(error) {
                return .cancelled
            }
            outcome = .failed(error)
            finishTransaction = nil
        }

        if let finishTransaction {
            await finishTransaction()
        }
        if !Task.isCancelled {
            await refresh()
        }
        return outcome
    }

    /// Cancels in-flight tasks, clears the service's persisted cache, and resets
    /// controller state back to ``EntitlementSnapshot/free``.
    public func reset() {
        tasks.cancelAll()
        requests.reset()
        activeRedemptionTokens.removeAll()
        activePurchase = nil
        snapshot = .free
        isLoading = false
        isRestoring = false
        isRedeemingCode = false
        isPurchasing = false
        syncBusyState()
        clearError()
        requestedReason = nil
        clearExternalRedemptionState()
        _ = service.clearCache()
        if !resetObservers.isEmpty {
            for observer in Array(resetObservers.values) {
                observer()
            }
        }
    }

    // MARK: - Internals

    private func beginRestoreIfAllowed() -> UUID? {
        guard !Task.isCancelled, !isPurchasing, !isRedeemingCode, !isRestoring else { return nil }
        clearError()
        let generation = requests.beginRestore()
        syncRequestFlags()
        return generation
    }

    private func completeRestore(generation: UUID) async {
        guard requests.isLive(generation) else { return }
        guard !Task.isCancelled else {
            handleCancellation(for: generation)
            return
        }
        let service = self.service
        let operationTask = Task {
            try await service.restorePurchases()
        }
        tasks.setRestoreTask(operationTask, generation: generation)
        await runTrackedOperation(generation: generation, operationTask: operationTask)
        tasks.clearRestoreTask(matching: generation)
    }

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
                    syncRequestFlags()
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
        syncRequestFlags()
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
        let previous = snapshot
        requests.acceptResult()
        snapshot = nextSnapshot
        syncRequestFlags()
        clearError()
        if !snapshotObservers.isEmpty {
            for observer in Array(snapshotObservers.values) {
                observer(previous, nextSnapshot)
            }
        }
    }

    private func syncRequestFlags() {
        let nextLoading = requests.isLoading
        if isLoading != nextLoading {
            isLoading = nextLoading
        }
        let nextRestoring = requests.isRestoring
        if isRestoring != nextRestoring {
            isRestoring = nextRestoring
        }
        syncBusyState()
    }

    private func syncBusyState() {
        let nextBusy = isLoading || isRestoring || isRedeemingCode || isPurchasing
        if isBusy != nextBusy {
            isBusy = nextBusy
        }
    }

    private func clearExternalRedemptionState() {
        isAwaitingExternalRedemption = false
        disarmForegroundActivationObserver()
    }

    private func disarmForegroundActivationObserver() {
        #if (os(macOS) && canImport(AppKit)) || ((os(iOS) || os(visionOS)) && canImport(UIKit))
        foregroundActivationObserver = nil
        #endif
    }

    fileprivate func handleForegroundActivationNotification() {
        guard isAwaitingExternalRedemption else { return }
        clearExternalRedemptionState()
        scheduleRedemptionRefresh()
    }

    private static func adaptVoidURLOpener(
        _ opener: (@MainActor (URL) async -> Void)?
    ) -> (@MainActor (URL) async -> Bool)? {
        guard let opener else { return nil }
        return { url in
            await opener(url)
            return true
        }
    }

    private static func defaultOpenURL(_ url: URL) async -> Bool {
        #if os(watchOS)
        paywallControllerLogger.notice("System URL opening for subscriptions is unavailable on watchOS.")
        return false
        #elseif canImport(UIKit)
        let selector = NSSelectorFromString("sharedApplication")
        guard
            UIApplication.responds(to: selector),
            let application = UIApplication.perform(selector)?.takeUnretainedValue() as? UIApplication
        else { return false }
        return await application.open(url)
        #elseif canImport(AppKit)
        return NSWorkspace.shared.open(url)
        #else
        _ = url
        return false
        #endif
    }
}

#if (os(macOS) && canImport(AppKit)) || ((os(iOS) || os(visionOS)) && canImport(UIKit))
private final class ForegroundActivationObserver: NSObject {
    private let center: NotificationCenter
    private weak var controller: PaywallController?

    private static var activationNotificationName: Notification.Name {
        #if os(macOS) && canImport(AppKit)
        NSApplication.didBecomeActiveNotification
        #else
        UIApplication.didBecomeActiveNotification
        #endif
    }

    init(center: NotificationCenter, controller: PaywallController) {
        self.center = center
        self.controller = controller
        super.init()
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive(_:)),
            name: Self.activationNotificationName,
            object: nil
        )
    }

    deinit {
        center.removeObserver(self)
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        _ = notification
        let target = controller
        Task { @MainActor [weak target] in
            target?.handleForegroundActivationNotification()
        }
    }
}
#endif

private final class PaywallTaskRegistry: Sendable {
    private struct State {
        var streamTask: (id: UUID, task: Task<Void, Never>)?
        var refreshTask: (generation: UUID, task: Task<EntitlementSnapshot, any Error>)?
        var restoreTasks: [UUID: Task<EntitlementSnapshot, any Error>] = [:]
        var dismissRefreshTask: Task<Void, Never>?
        var redemptionRefreshTask: Task<Void, Never>?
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

    func setRedemptionRefreshTask(_ task: Task<Void, Never>) {
        let previous = state.withLock { state -> Task<Void, Never>? in
            let prev = state.redemptionRefreshTask
            state.redemptionRefreshTask = task
            return prev
        }
        previous?.cancel()
    }

    private typealias CancelledTasks = (
        stream: Task<Void, Never>?,
        refresh: Task<EntitlementSnapshot, any Error>?,
        restores: [Task<EntitlementSnapshot, any Error>],
        dismissRefresh: Task<Void, Never>?,
        redemptionRefresh: Task<Void, Never>?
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
            let redemptionRefresh = state.redemptionRefreshTask
            state.redemptionRefreshTask = nil
            return (stream, refresh, restores, dismissRefresh, redemptionRefresh)
        }
        tasksToCancel.stream?.cancel()
        tasksToCancel.refresh?.cancel()
        for task in tasksToCancel.restores {
            task.cancel()
        }
        tasksToCancel.dismissRefresh?.cancel()
        tasksToCancel.redemptionRefresh?.cancel()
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
    var isRestoring: Bool { !restores.isEmpty }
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
