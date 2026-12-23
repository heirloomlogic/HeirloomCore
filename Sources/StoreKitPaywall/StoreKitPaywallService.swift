//
//  StoreKitPaywallService.swift
//  StoreKitPaywall
//

#if canImport(StoreKit)
import Foundation
internal import HeirloomSupport
import KeyValueStorage
public import PaywallCore
import Synchronization
#if canImport(UIKit) && !os(watchOS)
public import UIKit
#endif
import os

/// Native StoreKit 2 ``PaywallService`` with zero third-party dependencies.
///
/// Supports one-time lifetime unlocks, auto-renewable subscriptions,
/// app-level free trials (anchored to Apple-signed `AppTransaction.shared` or
/// a `SecureKeyValueStore`), native StoreKit introductory subscription trials,
/// and version-based grandfathering.
public actor StoreKitPaywallService: PaywallService, RedeemableProductIDProvider {
    /// Active StoreKit paywall configuration.
    public nonisolated let configuration: StoreKitPaywallConfiguration

    package nonisolated var configuredProductIDs: Set<String>? {
        configuration.allProductIDs
    }

    private let backend: any StoreKitBackend
    private let mockConfiguration: StoreKitMockBehavior?
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private let logger: Logger

    private var continuations: [UUID: AsyncStream<EntitlementSnapshot>.Continuation] = [:]
    private var unseededContinuationIDs: Set<UUID> = []
    private var pendingRegistrations: Set<UUID> = []
    private var updatesTask: Task<Void, Never>?
    private var updatesTaskID: UUID?
    private var statusUpdatesTask: Task<Void, Never>?
    private var statusUpdatesTaskID: UUID?
    private var trialExpiryTask: Task<Void, Never>?
    private var trialExpiryTaskID: UUID?
    private var scheduledTrialExpiryDate: Date?
    private var lastBroadcast: EntitlementSnapshot?
    private var latestCommittedSnapshot: EntitlementSnapshot?
    private var evaluationGeneration: UInt64 = 0
    private var committedGeneration: UInt64 = 0
    private var syncEpoch: UInt64 = 0
    private var invalidationEpoch: UInt64 = 0
    private nonisolated let cacheClearEpoch = Mutex<UInt64>(0)
    private var appliedCacheClearEpoch: UInt64 = 0
    private struct InFlightPurchase: Sendable {
        let transaction: StoreKitTransactionRecord
        let recordedAt: Date
    }

    private static let inFlightPurchaseTTL: TimeInterval = 30

    private var highestObservedClock: Date?
    private var inFlightPurchasedTransactions: [UInt64: InFlightPurchase] = [:]
    private var invalidatedPurchasedTransactionIDs: Set<UInt64> = []
    private var purchaseReconcileTasks: [UUID: Task<Void, Never>] = [:]

    /// Creates a StoreKit 2 paywall service with an explicit configuration.
    public init(
        configuration: StoreKitPaywallConfiguration,
        subsystem: String = "com.heirloomlogic.core",
        category: String = "StoreKitPaywall"
    ) {
        self.init(
            configuration: configuration,
            backend: LiveStoreKitBackend(),
            now: { Date() },
            subsystem: subsystem,
            category: category
        )
    }

    /// Creates a StoreKit 2 paywall service using the declarative configuration
    /// DSL.
    public init(
        subsystem: String = "com.heirloomlogic.core",
        category: String = "StoreKitPaywall",
        isolation: isolated (any Actor)? = #isolation,
        @StoreKitPaywallConfigurationBuilder configuration: () -> [any StoreKitPaywallRule]
    ) {
        self.init(
            configuration: StoreKitPaywallConfiguration(configuration),
            subsystem: subsystem,
            category: category
        )
    }

    /// Creates a deterministic mock `StoreKitPaywallService` for tests and
    /// SwiftUI previews without contacting StoreKit or App Store Connect.
    public static func mock(
        configuration: StoreKitPaywallConfiguration = .init(),
        products: [StoreKitProduct] = [],
        isPro: Bool = false,
        hasPermanentLicense: Bool = false,
        isInBillingGracePeriod: Bool = false,
        trial: TrialStatus = .none
    ) -> StoreKitPaywallService {
        let snapshot = EntitlementSnapshot(
            isPro: isPro || isInBillingGracePeriod,
            hasPermanentLicense: hasPermanentLicense,
            isInBillingGracePeriod: isInBillingGracePeriod,
            trial: trial,
            source: .live
        )
        let behavior = StoreKitMockBehavior(products: products, snapshot: snapshot)
        return StoreKitPaywallService(
            configuration: configuration,
            backend: MockStoreKitBackend(),
            mockBehavior: behavior
        )
    }

    init(
        configuration: StoreKitPaywallConfiguration,
        backend: any StoreKitBackend,
        mockBehavior: StoreKitMockBehavior? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await ContinuousClock().sleep(for: $0)
        },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        subsystem: String = "com.heirloomlogic.core",
        category: String = "StoreKitPaywall"
    ) {
        self.configuration = configuration
        self.backend = backend
        self.mockConfiguration = mockBehavior
        self.now = now
        self.sleep = sleep
        self.monotonicNow = monotonicNow
        self.logger = Logger(subsystem: subsystem, category: category)
        #if DEBUG
        if mockBehavior == nil {
            configuration.warnIfEmptyInDebug()
        }
        #endif
    }

    deinit {
        updatesTask?.cancel()
        statusUpdatesTask?.cancel()
        trialExpiryTask?.cancel()
        for task in purchaseReconcileTasks.values {
            task.cancel()
        }
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    /// Starts listening to `Transaction.updates` and
    /// `Product.SubscriptionInfo.Status.updates` eagerly, even before any
    /// ``customerInfoStream()`` subscriber attaches.
    public func startListening() {
        ensureListenersStarted()
    }

    var activeContinuationCount: Int {
        continuations.count
    }

    var hasScheduledTrialExpiryTask: Bool {
        trialExpiryTask != nil
    }

    var currentTrialExpiryTaskID: UUID? {
        trialExpiryTaskID
    }

    var hasLastBroadcast: Bool {
        lastBroadcast != nil
    }

    // MARK: - PaywallService

    /// Clears in-memory broadcast snapshots and pending purchase bookkeeping.
    @discardableResult
    public nonisolated func clearCache() -> Bool {
        cacheClearEpoch.withLock { $0 &+= 1 }
        return true
    }

    @discardableResult
    private func reconcileCacheClearIfNeeded() -> UInt64 {
        let epoch = cacheClearEpoch.withLock { $0 }
        guard epoch != appliedCacheClearEpoch else { return epoch }
        appliedCacheClearEpoch = epoch
        lastBroadcast = nil
        latestCommittedSnapshot = nil
        unseededContinuationIDs.removeAll()
        inFlightPurchasedTransactions.removeAll()
        trialExpiryTask?.cancel()
        trialExpiryTask = nil
        trialExpiryTaskID = nil
        scheduledTrialExpiryDate = nil
        committedGeneration = beginEvaluation()
        return epoch
    }

    /// Evaluates current StoreKit entitlements, grandfathering, and free-trial
    /// status.
    public func customerInfo() async throws -> EntitlementSnapshot {
        for _ in 0..<8 {
            try Task.checkCancellation()
            let startEpoch = reconcileCacheClearIfNeeded()
            let generation = beginEvaluation()
            let evaluated = try await evaluateSnapshot()
            try Task.checkCancellation()
            let endEpoch = reconcileCacheClearIfNeeded()
            if endEpoch != startEpoch || evaluated.invalidatedDuringEval {
                continue
            }
            let snapshot = evaluated.snapshot
            if generation >= committedGeneration {
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                if lastBroadcast != nil || !continuations.isEmpty, snapshot != lastBroadcast {
                    broadcast(snapshot)
                } else {
                    deliverToUnseededContinuations(snapshot)
                    scheduleTrialExpiryIfNeeded(for: snapshot)
                }
                return snapshot
            }
            return latestCommittedSnapshot ?? lastBroadcast ?? snapshot
        }
        throw EntitlementReadError.superseded
    }

    /// Long-lived multicast stream emitting entitlement snapshots on registration
    /// and whenever transactions, status updates, purchases, restores, or trial
    /// expiry change entitlement.
    public nonisolated func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            let registerTask = Task {
                await self.register(id, continuation)
            }
            continuation.onTermination = { [weak self] _ in
                registerTask.cancel()
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    /// Calls `AppStore.sync()`, re-evaluates current entitlements, broadcasts any
    /// change to stream subscribers, and returns the resulting snapshot.
    public func restorePurchases() async throws -> EntitlementSnapshot {
        try Task.checkCancellation()
        _ = reconcileCacheClearIfNeeded()
        let preSyncTransactionIDs = Set(inFlightPurchasedTransactions.keys)
        try await backend.sync()
        try Task.checkCancellation()
        var postSyncEpoch = reconcileCacheClearIfNeeded()
        syncEpoch &+= 1
        for id in preSyncTransactionIDs {
            inFlightPurchasedTransactions.removeValue(forKey: id)
        }
        for _ in 0..<8 {
            try Task.checkCancellation()
            let generation = beginEvaluation()
            let evaluated = try await evaluateSnapshot()
            try Task.checkCancellation()
            let endEpoch = reconcileCacheClearIfNeeded()
            if endEpoch != postSyncEpoch || evaluated.invalidatedDuringEval {
                postSyncEpoch = endEpoch
                continue
            }
            let snapshot = evaluated.snapshot
            if generation >= committedGeneration {
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                if lastBroadcast == nil || snapshot != lastBroadcast {
                    broadcast(snapshot)
                } else {
                    deliverToUnseededContinuations(snapshot)
                    scheduleTrialExpiryIfNeeded(for: snapshot)
                }
                return snapshot
            }
            return latestCommittedSnapshot ?? lastBroadcast ?? snapshot
        }
        throw EntitlementReadError.superseded
    }

    // MARK: - Products & Purchases

    /// Loads StoreKit product metadata for all configured subscription and
    /// lifetime product identifiers, sorted by price ascending then identifier.
    public func products() async throws -> [StoreKitProduct] {
        if let mockConfiguration {
            return mockConfiguration.products.sorted { lhs, rhs in
                if lhs.price != rhs.price { return lhs.price < rhs.price }
                return lhs.id < rhs.id
            }
        }
        let ids = configuration.allProductIDs
        guard !ids.isEmpty else { return [] }
        let metadata = try await backend.products(for: ids)
        return metadata.compactMap { item -> StoreKitProduct? in
            let kind: StoreKitProduct.Kind
            if configuration.lifetimeProductIDs.contains(item.id) {
                kind = .lifetime
            } else if configuration.subscriptionProductIDs.contains(item.id) {
                kind = .subscription
            } else {
                return nil
            }
            #if DEBUG
            warnIfUnexpectedProductType(item, configuredKind: kind)
            #endif
            return StoreKitProduct(
                id: item.id,
                displayName: item.displayName,
                description: item.description,
                displayPrice: item.displayPrice,
                price: item.price,
                kind: kind,
                currencyCode: item.currencyCode,
                subscriptionPeriod: item.subscriptionPeriod,
                introductoryOffer: item.introductoryOffer,
                isEligibleForIntroductoryOffer: item.isEligibleForIntroductoryOffer
            )
        }
        .sorted { lhs, rhs in
            if lhs.price != rhs.price { return lhs.price < rhs.price }
            return lhs.id < rhs.id
        }
    }

    /// Loads StoreKit product metadata for a single configured product identifier.
    public func product(for productID: String) async throws -> StoreKitProduct {
        if let mockConfiguration {
            try validateMockProductID(productID, mock: mockConfiguration)
            guard let found = mockConfiguration.products.first(where: { $0.id == productID }) else {
                throw StoreKitPaywallError.productNotFound(productID)
            }
            return found
        }
        guard configuration.allProductIDs.contains(productID) else {
            throw StoreKitPaywallError.unconfiguredProduct(productID)
        }
        let metadata = try await backend.products(for: [productID])
        guard let item = metadata.first(where: { $0.id == productID }) else {
            throw StoreKitPaywallError.productNotFound(productID)
        }
        let kind: StoreKitProduct.Kind =
            configuration.lifetimeProductIDs.contains(productID) ? .lifetime : .subscription
        #if DEBUG
        warnIfUnexpectedProductType(item, configuredKind: kind)
        #endif
        return StoreKitProduct(
            id: item.id,
            displayName: item.displayName,
            description: item.description,
            displayPrice: item.displayPrice,
            price: item.price,
            kind: kind,
            currencyCode: item.currencyCode,
            subscriptionPeriod: item.subscriptionPeriod,
            introductoryOffer: item.introductoryOffer,
            isEligibleForIntroductoryOffer: item.isEligibleForIntroductoryOffer
        )
    }

    /// Initiates a StoreKit purchase for a configured product identifier.
    @available(visionOS, unavailable, message: "Use purchase(_:confirmIn:) on visionOS.")
    public func purchase(_ productID: String) async throws -> StoreKitPurchaseResult {
        #if os(visionOS)
        fatalError("Use purchase(_:confirmIn:) on visionOS.")
        #else
        if let mockConfiguration {
            try validateMockProductID(productID, mock: mockConfiguration)
            broadcast(mockConfiguration.snapshot)
            return .purchased(mockConfiguration.snapshot)
        }
        guard configuration.allProductIDs.contains(productID) else {
            throw StoreKitPaywallError.unconfiguredProduct(productID)
        }
        let purchaseEpoch = reconcileCacheClearIfNeeded()
        let outcome = try await backend.purchase(productID: productID)
        return try await completePurchase(
            productID: productID,
            outcome: outcome,
            purchaseEpoch: purchaseEpoch
        )
        #endif
    }

    /// Initiates a StoreKit purchase for a previously fetched ``StoreKitProduct``.
    @available(visionOS, unavailable, message: "Use purchase(_:confirmIn:) on visionOS.")
    public func purchase(_ product: StoreKitProduct) async throws -> StoreKitPurchaseResult {
        try await purchase(product.id)
    }

    #if canImport(UIKit) && !os(watchOS)
    /// Initiates a StoreKit purchase confirmed in the specified `UIScene`.
    public func purchase(
        _ productID: String,
        confirmIn scene: UIScene
    ) async throws -> StoreKitPurchaseResult {
        if let mockConfiguration {
            try validateMockProductID(productID, mock: mockConfiguration)
            broadcast(mockConfiguration.snapshot)
            return .purchased(mockConfiguration.snapshot)
        }
        guard configuration.allProductIDs.contains(productID) else {
            throw StoreKitPaywallError.unconfiguredProduct(productID)
        }
        let purchaseEpoch = reconcileCacheClearIfNeeded()
        let outcome = try await backend.purchase(productID: productID, confirmIn: scene)
        return try await completePurchase(
            productID: productID,
            outcome: outcome,
            purchaseEpoch: purchaseEpoch
        )
    }

    /// Initiates a StoreKit purchase for a previously fetched ``StoreKitProduct``
    /// confirmed in the specified `UIScene`.
    public func purchase(
        _ product: StoreKitProduct,
        confirmIn scene: UIScene
    ) async throws -> StoreKitPurchaseResult {
        try await purchase(product.id, confirmIn: scene)
    }
    #endif

    private func completePurchase(
        productID: String,
        outcome: StoreKitBackendPurchaseOutcome,
        purchaseEpoch: UInt64
    ) async throws -> StoreKitPurchaseResult {
        switch outcome {
        case .success(let transaction):
            guard transaction.isVerified else {
                let reason = transaction.verificationFailureReason ?? "Unverified JWS signature."
                logger.warning(
                    "Rejected unverified purchase for \(productID, privacy: .public): \(reason)"
                )
                throw StoreKitPaywallError.unverifiedTransaction(
                    productID: productID,
                    reason: reason
                )
            }
            await transaction.finish()
            let postFinishEpoch = reconcileCacheClearIfNeeded()
            let currentTime = now()
            let alreadyInvalidated = invalidatedPurchasedTransactionIDs.contains(transaction.id)
            let shouldPreserveInFlight = postFinishEpoch == purchaseEpoch && !alreadyInvalidated
            if shouldPreserveInFlight {
                inFlightPurchasedTransactions[transaction.id] = InFlightPurchase(
                    transaction: transaction,
                    recordedAt: currentTime
                )
            }
            do {
                for attempt in 0..<8 {
                    try Task.checkCancellation()
                    let startEpoch = reconcileCacheClearIfNeeded()
                    let startSyncEpoch = syncEpoch
                    let generation = beginEvaluation()
                    let included =
                        (attempt == 0 && startEpoch == purchaseEpoch && shouldPreserveInFlight
                            && !invalidatedPurchasedTransactionIDs.contains(transaction.id))
                        ? transaction : nil
                    let evaluated = try await evaluateSnapshot(including: included)
                    try Task.checkCancellation()
                    let endEpoch = reconcileCacheClearIfNeeded()
                    if endEpoch != startEpoch || evaluated.invalidatedDuringEval {
                        continue
                    }
                    let snapshot = evaluated.snapshot
                    if generation >= committedGeneration {
                        committedGeneration = generation
                        latestCommittedSnapshot = snapshot
                        broadcast(snapshot)
                        return .purchased(snapshot)
                    }
                    if syncEpoch == startSyncEpoch {
                        return .purchased(latestCommittedSnapshot ?? lastBroadcast ?? snapshot)
                    }
                    return .purchased(snapshot)
                }
                throw EntitlementReadError.superseded
            } catch {
                if error is CancellationError || Task.isCancelled {
                    schedulePostPurchaseReconciliation(
                        transaction: transaction,
                        purchaseEpoch: purchaseEpoch,
                        shouldPreserveInFlight: shouldPreserveInFlight
                    )
                }
                throw error
            }
        case .pending:
            return .pending
        case .userCancelled:
            return .userCancelled
        case .unknown:
            throw StoreKitPaywallError.unknownPurchaseResult
        }
    }

    private func schedulePostPurchaseReconciliation(
        transaction: StoreKitTransactionRecord,
        purchaseEpoch: UInt64,
        shouldPreserveInFlight: Bool
    ) {
        guard reconcileCacheClearIfNeeded() == purchaseEpoch,
            shouldPreserveInFlight,
            !invalidatedPurchasedTransactionIDs.contains(transaction.id)
        else { return }
        let taskID = UUID()
        purchaseReconcileTasks[taskID] = Task { [weak self] in
            guard let self else { return }
            await self.reconcileCancelledFinishedPurchase(
                taskID: taskID,
                transaction: transaction,
                purchaseEpoch: purchaseEpoch
            )
        }
    }

    private func reconcileCancelledFinishedPurchase(
        taskID: UUID,
        transaction: StoreKitTransactionRecord,
        purchaseEpoch: UInt64
    ) async {
        defer { purchaseReconcileTasks.removeValue(forKey: taskID) }
        for attempt in 0..<8 {
            guard !Task.isCancelled else { return }
            let startEpoch = reconcileCacheClearIfNeeded()
            guard startEpoch == purchaseEpoch else { return }
            let generation = beginEvaluation()
            let included =
                (attempt == 0 && !invalidatedPurchasedTransactionIDs.contains(transaction.id))
                ? transaction : nil
            do {
                let evaluated = try await evaluateSnapshot(including: included)
                guard reconcileCacheClearIfNeeded() == startEpoch else { return }
                if evaluated.invalidatedDuringEval {
                    continue
                }
                if generation >= committedGeneration {
                    let snapshot = evaluated.snapshot
                    committedGeneration = generation
                    latestCommittedSnapshot = snapshot
                    broadcast(snapshot)
                }
                return
            } catch {
                logger.warning(
                    "Post-cancellation entitlement reconciliation failed for \(transaction.productID, privacy: .public): \(error.localizedDescription)"
                )
                return
            }
        }
    }

    // MARK: - Stream lifecycle

    private func register(
        _ id: UUID,
        _ continuation: AsyncStream<EntitlementSnapshot>.Continuation
    ) async {
        guard !Task.isCancelled else { return }
        _ = reconcileCacheClearIfNeeded()
        pendingRegistrations.insert(id)
        ensureListenersStarted()
        while !Task.isCancelled {
            let startEpoch = appliedCacheClearEpoch
            let generation = beginEvaluation()
            let evaluated: (snapshot: EntitlementSnapshot, invalidatedDuringEval: Bool)
            do {
                evaluated = try await evaluateSnapshot()
            } catch {
                let endEpoch = reconcileCacheClearIfNeeded()
                if endEpoch != startEpoch {
                    continue
                }
                logger.warning(
                    "Initial entitlement evaluation failed on customerInfoStream(): \(error.localizedDescription)"
                )
                guard !Task.isCancelled, pendingRegistrations.remove(id) != nil else { return }
                continuations[id] = continuation
                if generation < committedGeneration,
                    let newer = latestCommittedSnapshot
                {
                    if lastBroadcast == nil || newer != lastBroadcast {
                        broadcast(newer)
                    } else {
                        continuation.yield(newer)
                        deliverToUnseededContinuations(newer)
                        scheduleTrialExpiryIfNeeded(for: newer)
                    }
                } else {
                    unseededContinuationIDs.insert(id)
                }
                return
            }
            let endEpoch = reconcileCacheClearIfNeeded()
            if endEpoch != startEpoch || evaluated.invalidatedDuringEval {
                continue
            }
            let snapshot = evaluated.snapshot
            guard !Task.isCancelled, pendingRegistrations.remove(id) != nil else { return }
            continuations[id] = continuation
            let current: EntitlementSnapshot
            if generation >= committedGeneration {
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                current = snapshot
            } else {
                current = latestCommittedSnapshot ?? lastBroadcast ?? snapshot
            }
            if lastBroadcast == nil || current != lastBroadcast {
                broadcast(current)
            } else {
                continuation.yield(current)
                deliverToUnseededContinuations(current)
                scheduleTrialExpiryIfNeeded(for: current)
            }
            return
        }
    }

    private func removeContinuation(_ id: UUID) {
        pendingRegistrations.remove(id)
        continuations[id] = nil
        unseededContinuationIDs.remove(id)
        if continuations.isEmpty && pendingRegistrations.isEmpty {
            trialExpiryTask?.cancel()
            trialExpiryTask = nil
            trialExpiryTaskID = nil
            scheduledTrialExpiryDate = nil
        }
    }

    private func ensureListenersStarted() {
        if updatesTask == nil {
            let taskID = UUID()
            updatesTaskID = taskID
            let updates = backend.transactionUpdates()
            updatesTask = Task { [weak self] in
                for await transaction in updates {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    await self.handleTransactionUpdate(transaction)
                }
                await self?.clearUpdatesTask(id: taskID)
            }
        }
        if statusUpdatesTask == nil, !configuration.subscriptionProductIDs.isEmpty {
            let taskID = UUID()
            statusUpdatesTaskID = taskID
            let statusUpdates = backend.subscriptionStatusUpdates()
            statusUpdatesTask = Task { [weak self] in
                for await _ in statusUpdates {
                    if Task.isCancelled { break }
                    guard let self else { break }
                    await self.handleSubscriptionStatusUpdate()
                }
                await self?.clearStatusUpdatesTask(id: taskID)
            }
        }
    }

    private func clearUpdatesTask(id: UUID) {
        guard updatesTaskID == id else { return }
        updatesTask = nil
        updatesTaskID = nil
    }

    private func clearStatusUpdatesTask(id: UUID) {
        guard statusUpdatesTaskID == id else { return }
        statusUpdatesTask = nil
        statusUpdatesTaskID = nil
    }

    private func recordInvalidatedTransactionID(_ id: UInt64) {
        if invalidatedPurchasedTransactionIDs.insert(id).inserted {
            invalidationEpoch &+= 1
        }
    }

    private func handleTransactionUpdate(_ transaction: StoreKitTransactionRecord) async {
        guard configuration.allProductIDs.contains(transaction.productID) else { return }
        guard transaction.isVerified else {
            let reason = transaction.verificationFailureReason ?? "Unverified JWS signature."
            logger.warning(
                "Ignored unverified transaction update for \(transaction.productID, privacy: .public): \(reason)"
            )
            return
        }
        _ = reconcileCacheClearIfNeeded()
        if transaction.revocationDate != nil || transaction.isUpgraded {
            recordInvalidatedTransactionID(transaction.id)
            inFlightPurchasedTransactions.removeValue(forKey: transaction.id)
        }
        await transaction.finish()
        for _ in 0..<8 {
            guard !Task.isCancelled else { return }
            let startEpoch = reconcileCacheClearIfNeeded()
            let generation = beginEvaluation()
            do {
                let evaluated = try await evaluateSnapshot()
                let endEpoch = reconcileCacheClearIfNeeded()
                guard endEpoch == startEpoch else { return }
                if evaluated.invalidatedDuringEval { continue }
                guard generation >= committedGeneration else { return }
                let snapshot = evaluated.snapshot
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                if snapshot != lastBroadcast {
                    broadcast(snapshot)
                } else {
                    deliverToUnseededContinuations(snapshot)
                    scheduleTrialExpiryIfNeeded(for: snapshot)
                }
                return
            } catch {
                logger.warning(
                    "Entitlement evaluation failed after transaction update: \(error.localizedDescription)"
                )
                return
            }
        }
    }

    private func handleSubscriptionStatusUpdate() async {
        for _ in 0..<8 {
            guard !Task.isCancelled else { return }
            let startEpoch = reconcileCacheClearIfNeeded()
            let generation = beginEvaluation()
            do {
                let evaluated = try await evaluateSnapshot()
                let endEpoch = reconcileCacheClearIfNeeded()
                guard endEpoch == startEpoch else { return }
                if evaluated.invalidatedDuringEval { continue }
                guard generation >= committedGeneration else { return }
                let snapshot = evaluated.snapshot
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                if snapshot != lastBroadcast {
                    broadcast(snapshot)
                } else {
                    deliverToUnseededContinuations(snapshot)
                    scheduleTrialExpiryIfNeeded(for: snapshot)
                }
                return
            } catch {
                logger.warning(
                    "Entitlement evaluation failed after subscription status update: \(error.localizedDescription)"
                )
                return
            }
        }
    }

    private func broadcast(_ snapshot: EntitlementSnapshot) {
        latestCommittedSnapshot = snapshot
        lastBroadcast = snapshot
        unseededContinuationIDs.removeAll()
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
        scheduleTrialExpiryIfNeeded(for: snapshot)
    }

    private func deliverToUnseededContinuations(_ snapshot: EntitlementSnapshot) {
        guard !unseededContinuationIDs.isEmpty else { return }
        let ids = unseededContinuationIDs
        unseededContinuationIDs.removeAll()
        for id in ids {
            continuations[id]?.yield(snapshot)
        }
    }

    private func scheduleTrialExpiryIfNeeded(for snapshot: EntitlementSnapshot) {
        guard mockConfiguration == nil,
            !continuations.isEmpty,
            case .active(_, let expiresAt) = snapshot.trial
        else {
            trialExpiryTask?.cancel()
            trialExpiryTask = nil
            trialExpiryTaskID = nil
            scheduledTrialExpiryDate = nil
            return
        }

        if scheduledTrialExpiryDate == expiresAt, trialExpiryTask != nil {
            return
        }

        trialExpiryTask?.cancel()
        trialExpiryTask = nil
        trialExpiryTaskID = nil
        scheduledTrialExpiryDate = expiresAt

        let taskID = UUID()
        trialExpiryTaskID = taskID
        let initialWallClock: Date =
            if !snapshot.isPro, let observed = highestObservedClock {
                max(observed, now())
            } else {
                now()
            }
        let now = self.now
        let sleep = self.sleep
        let monotonicNow = self.monotonicNow
        let rollbackTolerance = configuration.trial?.clockSkewToleranceInterval ?? 60
        trialExpiryTask = Task { [weak self] in
            let maxChunkSeconds: TimeInterval = 86_400
            var lastWallClock = initialWallClock
            var lastReportedWallClock = initialWallClock
            var remainingBudget = expiresAt.timeIntervalSince(initialWallClock)
            while !Task.isCancelled {
                let current = now()
                if current < lastWallClock.addingTimeInterval(-rollbackTolerance) {
                    break
                }
                lastWallClock = max(lastWallClock, current)
                if lastWallClock > lastReportedWallClock, let self {
                    lastReportedWallClock = lastWallClock
                    await self.recordObservedTrialClock(lastWallClock)
                }
                let remaining = min(expiresAt.timeIntervalSince(lastWallClock), remainingBudget)
                guard remaining > 0 else { break }
                let sleepSeconds = min(remaining, maxChunkSeconds)
                let monotonicStart = monotonicNow()
                do {
                    try await sleep(.seconds(sleepSeconds))
                } catch {
                    return
                }
                let elapsed = max(0, monotonicStart.duration(to: monotonicNow()).timeInterval)
                remainingBudget -= elapsed
                if elapsed > 0 {
                    lastWallClock = lastWallClock.addingTimeInterval(elapsed)
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.refreshAfterTrialExpiry(
                taskID: taskID,
                observedWallClock: lastWallClock
            )
        }
    }

    private func recordObservedTrialClock(_ observed: Date, throttled: Bool = true) {
        _ = reconcileCacheClearIfNeeded()
        highestObservedClock = highestObservedClock.map { max($0, observed) } ?? observed
        guard let trialConfig = configuration.trial else { return }
        let anchorStore: any SecureKeyValueStore =
            switch trialConfig.anchor.storage {
            case .appTransaction(let fallbackStore):
                fallbackStore
            case .keyValueStore(let store):
                store
            }
        let writeInterval = min(30, max(1, trialConfig.clockSkewToleranceInterval / 2))
        switch anchorStore.lookup(.storeKitTrialLastSeenDate) {
        case .found(let persistedLastSeen):
            let shouldWrite =
                throttled
                ? observed.timeIntervalSince(persistedLastSeen) >= writeInterval
                : observed > persistedLastSeen
            if shouldWrite {
                _ = anchorStore.setValue(observed, for: .storeKitTrialLastSeenDate)
            }
        case .missing:
            _ = anchorStore.setValue(observed, for: .storeKitTrialLastSeenDate)
        case .unreadable, .undecodable:
            break
        }
    }

    func refreshAfterTrialExpiry(
        taskID: UUID,
        observedWallClock: Date? = nil,
        retryAttempt: Int = 0
    ) async {
        _ = reconcileCacheClearIfNeeded()
        guard trialExpiryTaskID == taskID else { return }
        trialExpiryTask = nil
        trialExpiryTaskID = nil
        scheduledTrialExpiryDate = nil
        if let observedWallClock {
            recordObservedTrialClock(observedWallClock, throttled: false)
        }
        guard !continuations.isEmpty else { return }
        for _ in 0..<8 {
            guard !Task.isCancelled else { return }
            let startEpoch = reconcileCacheClearIfNeeded()
            let generation = beginEvaluation()
            do {
                let evaluated = try await evaluateSnapshot()
                let endEpoch = reconcileCacheClearIfNeeded()
                guard endEpoch == startEpoch else { return }
                if evaluated.invalidatedDuringEval { continue }
                guard generation >= committedGeneration else { return }
                let snapshot = evaluated.snapshot
                committedGeneration = generation
                latestCommittedSnapshot = snapshot
                if snapshot != lastBroadcast {
                    broadcast(snapshot)
                } else {
                    deliverToUnseededContinuations(snapshot)
                    scheduleTrialExpiryIfNeeded(for: snapshot)
                }
                return
            } catch {
                logger.warning(
                    "Entitlement evaluation failed on trial expiry: \(error.localizedDescription)"
                )
                guard !Task.isCancelled,
                    reconcileCacheClearIfNeeded() == startEpoch,
                    !continuations.isEmpty,
                    trialExpiryTaskID == nil,
                    generation >= committedGeneration
                else {
                    return
                }
                let delaySeconds = min(60.0, 5.0 * pow(2.0, Double(min(retryAttempt, 4))))
                let retryTaskID = UUID()
                let sleep = self.sleep
                let nextAttempt = retryAttempt + 1
                trialExpiryTaskID = retryTaskID
                trialExpiryTask = Task { [weak self] in
                    do {
                        try await sleep(.seconds(delaySeconds))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    await self.refreshAfterTrialExpiry(taskID: retryTaskID, retryAttempt: nextAttempt)
                }
                return
            }
        }
    }

    private func beginEvaluation() -> UInt64 {
        evaluationGeneration += 1
        return evaluationGeneration
    }

    // MARK: - Entitlement & Trial evaluation

    private func evaluateSnapshot(
        including justPurchased: StoreKitTransactionRecord? = nil
    ) async throws -> (snapshot: EntitlementSnapshot, invalidatedDuringEval: Bool) {
        if let mockConfiguration {
            return (mockConfiguration.snapshot, false)
        }
        let currentTime = now()
        let startEpoch = reconcileCacheClearIfNeeded()
        let startSyncEpoch = syncEpoch
        pruneInFlightPurchases(at: currentTime, liveRecords: [])
        let preAwaitPending = Array(inFlightPurchasedTransactions.values)
        var records = await backend.currentEntitlements()
        let endEpoch = reconcileCacheClearIfNeeded()
        guard endEpoch == startEpoch else {
            return (EntitlementSnapshot(), false)
        }
        let postFetchTime = max(currentTime, now())
        for record in records where record.isVerified {
            if record.revocationDate != nil || record.isUpgraded {
                recordInvalidatedTransactionID(record.id)
            }
            inFlightPurchasedTransactions.removeValue(forKey: record.id)
        }
        let evaluatedInvalidationEpoch = invalidationEpoch
        let liveRecords = records
        pruneInFlightPurchases(at: postFetchTime, liveRecords: liveRecords)
        var seenIDs = Set(records.lazy.filter(\.isVerified).map(\.id))
        if let justPurchased,
            !invalidatedPurchasedTransactionIDs.contains(justPurchased.id),
            justPurchased.revocationDate == nil,
            !justPurchased.isUpgraded,
            justPurchased.expirationDate.map({ $0 > postFetchTime }) ?? true,
            !isSupersededByLiveRecords(justPurchased, at: postFetchTime, liveRecords: liveRecords),
            seenIDs.insert(justPurchased.id).inserted
        {
            records.append(justPurchased)
        }
        for entry in inFlightPurchasedTransactions.values
        where isInFlightValid(entry, at: postFetchTime, liveRecords: liveRecords)
            && seenIDs.insert(entry.transaction.id).inserted
        {
            records.append(entry.transaction)
        }
        if syncEpoch == startSyncEpoch {
            for entry in preAwaitPending
            where isInFlightValid(entry, at: postFetchTime, liveRecords: liveRecords)
                && seenIDs.insert(entry.transaction.id).inserted
            {
                records.append(entry.transaction)
            }
        }

        var isPro = false
        var hasPermanentLicense = false
        var isInBillingGracePeriod = false
        var hasPaidSubscription = false
        var expiredSubscriptionGroupIDs: Set<String> = []
        var nativeSubTrial: (startedAt: Date, expiresAt: Date)?

        for record in records {
            guard record.isVerified else {
                logger.warning(
                    "Ignored unverified entitlement for \(record.productID, privacy: .public)"
                )
                continue
            }
            guard record.revocationDate == nil,
                !record.isUpgraded,
                !invalidatedPurchasedTransactionIDs.contains(record.id)
            else { continue }
            if let expiration = record.expirationDate, expiration <= postFetchTime {
                if configuration.subscriptionProductIDs.contains(record.productID),
                    record.productType == nil || record.productType == .autoRenewable,
                    let groupID = record.subscriptionGroupID
                {
                    expiredSubscriptionGroupIDs.insert(groupID)
                }
                continue
            }

            if configuration.lifetimeProductIDs.contains(record.productID) {
                guard record.productType == nil || record.productType == .nonConsumable else {
                    logger.warning(
                        "Ignored entitlement '\(record.productID, privacy: .public)' configured as Lifetime because StoreKit reported unexpected productType."
                    )
                    continue
                }
                hasPermanentLicense = true
            } else if configuration.subscriptionProductIDs.contains(record.productID) {
                guard record.expirationDate != nil,
                    record.productType == nil || record.productType == .autoRenewable
                else {
                    logger.warning(
                        "Ignored entitlement '\(record.productID, privacy: .public)' configured as Subscription without auto-renewable expiration."
                    )
                    continue
                }
                isPro = true
                if record.isIntroductoryFreeTrial, let expiresAt = record.expirationDate {
                    if let existing = nativeSubTrial {
                        if expiresAt > existing.expiresAt {
                            nativeSubTrial = (record.purchaseDate, expiresAt)
                        }
                    } else {
                        nativeSubTrial = (record.purchaseDate, expiresAt)
                    }
                } else {
                    hasPaidSubscription = true
                }
            }
        }

        var appTransactionMemo: StoreKitAppTransactionInfo??
        if !hasPermanentLicense,
            let grandfather = configuration.grandfather
        {
            let appTx = await backend.appTransaction()
            appTransactionMemo = .some(appTx)
            if let appTx,
                appTx.environment == .production,
                appTx.revocationDate == nil,
                let cutoff = grandfather.cutoff(for: appTx.originalPlatform),
                StoreKitAppVersion.isEarlier(appTx.originalAppVersion, than: cutoff)
            {
                hasPermanentLicense = true
            }
        }
        guard reconcileCacheClearIfNeeded() == startEpoch else {
            return (EntitlementSnapshot(), false)
        }

        if !hasPermanentLicense,
            !hasPaidSubscription,
            !configuration.subscriptionProductIDs.isEmpty,
            !expiredSubscriptionGroupIDs.isEmpty
        {
            do {
                if try await backend.isInBillingGracePeriod(
                    for: configuration.subscriptionProductIDs,
                    groupIDs: expiredSubscriptionGroupIDs,
                    now: postFetchTime
                ) {
                    isPro = true
                    isInBillingGracePeriod = true
                    hasPaidSubscription = true
                }
            } catch {
                guard isPro else { throw error }
                logger.warning(
                    "Billing grace period lookup failed while another subscription is active: \(error.localizedDescription)"
                )
            }
        }

        guard reconcileCacheClearIfNeeded() == startEpoch else {
            return (EntitlementSnapshot(), false)
        }

        let trial = await resolveTrialStatus(
            isPro: isPro,
            hasPermanentLicense: hasPermanentLicense,
            nativeSubTrial: hasPaidSubscription ? nil : nativeSubTrial,
            expectedEpoch: startEpoch,
            prefetchedAppTransaction: appTransactionMemo,
            now: postFetchTime
        )

        let snapshot = EntitlementSnapshot(
            isPro: isPro,
            hasPermanentLicense: hasPermanentLicense,
            isInBillingGracePeriod: isInBillingGracePeriod,
            trial: trial,
            source: .live
        )
        return (snapshot, invalidationEpoch != evaluatedInvalidationEpoch)
    }

    private func resolveTrialStatus(
        isPro: Bool,
        hasPermanentLicense: Bool,
        nativeSubTrial: (startedAt: Date, expiresAt: Date)?,
        expectedEpoch: UInt64,
        prefetchedAppTransaction: StoreKitAppTransactionInfo??,
        now currentTime: Date
    ) async -> TrialStatus {
        if hasPermanentLicense {
            return .none
        }

        if isPro {
            if let nativeSubTrial {
                return .active(
                    startedAt: nativeSubTrial.startedAt,
                    expiresAt: nativeSubTrial.expiresAt
                )
            }
            return .none
        }

        guard let trialConfig = configuration.trial else {
            return .none
        }
        guard
            let startedAt = await resolveTrialStartDate(
                using: trialConfig,
                expectedEpoch: expectedEpoch,
                prefetchedAppTransaction: prefetchedAppTransaction,
                now: currentTime
            ),
            reconcileCacheClearIfNeeded() == expectedEpoch
        else {
            return .none
        }

        if trialConfig.durationInterval <= 0 {
            return .expired(endedAt: startedAt)
        }
        let expiresAt = startedAt.addingTimeInterval(trialConfig.durationInterval)

        let anchorStore: any SecureKeyValueStore =
            switch trialConfig.anchor.storage {
            case .appTransaction(let fallbackStore):
                fallbackStore
            case .keyValueStore(let store):
                store
            }

        var highWater = highestObservedClock
        let lastSeenLookup = anchorStore.lookup(.storeKitTrialLastSeenDate)
        switch lastSeenLookup {
        case .found(let persistedLastSeen):
            highWater = highWater.map { max($0, persistedLastSeen) } ?? persistedLastSeen
        case .unreadable:
            logger.warning(
                "Unable to read trial last-seen date from SecureKeyValueStore; trial inactive until readable."
            )
            return .none
        case .undecodable:
            logger.warning(
                "Corrupt trial last-seen date in SecureKeyValueStore; failing closed until cleared or overwritten."
            )
            return .none
        case .missing:
            break
        }

        let rolledBackBeforeStart =
            currentTime < startedAt.addingTimeInterval(-trialConfig.clockSkewToleranceInterval)
        let rolledBackBeforeHighWater =
            highWater.map {
                currentTime < $0.addingTimeInterval(-trialConfig.clockSkewToleranceInterval)
            } ?? false
        if rolledBackBeforeStart || rolledBackBeforeHighWater {
            if let highWater {
                highestObservedClock = highWater
                switch lastSeenLookup {
                case .missing:
                    _ = anchorStore.setValue(highWater, for: .storeKitTrialLastSeenDate)
                case .found(let persistedLastSeen) where highWater > persistedLastSeen:
                    _ = anchorStore.setValue(highWater, for: .storeKitTrialLastSeenDate)
                case .found, .unreadable, .undecodable:
                    break
                }
            }
            return .expired(endedAt: expiresAt)
        }

        guard reconcileCacheClearIfNeeded() == expectedEpoch else {
            return .none
        }

        let effectiveTime = highWater.map { max($0, currentTime) } ?? currentTime
        highestObservedClock = effectiveTime
        switch lastSeenLookup {
        case .found(let persistedLastSeen):
            let writeInterval = min(30, max(1, trialConfig.clockSkewToleranceInterval / 2))
            let crossedExpiry = persistedLastSeen < expiresAt && effectiveTime >= expiresAt
            if effectiveTime.timeIntervalSince(persistedLastSeen) >= writeInterval || crossedExpiry {
                _ = anchorStore.setValue(effectiveTime, for: .storeKitTrialLastSeenDate)
            }
        case .missing:
            guard anchorStore.setValue(effectiveTime, for: .storeKitTrialLastSeenDate) else {
                logger.warning(
                    "Unable to persist trial last-seen date in SecureKeyValueStore; trial inactive until store is writable."
                )
                return .none
            }
        case .unreadable, .undecodable:
            break
        }

        if effectiveTime >= expiresAt {
            return .expired(endedAt: expiresAt)
        }
        return .active(startedAt: startedAt, expiresAt: expiresAt)
    }

    static let sandboxPlaceholderPurchaseDate = Date(timeIntervalSince1970: 1_375_340_400)

    private func resolveTrialStartDate(
        using trial: Trial,
        expectedEpoch: UInt64,
        prefetchedAppTransaction: StoreKitAppTransactionInfo??,
        now currentTime: Date
    ) async -> Date? {
        switch trial.anchor.storage {
        case .appTransaction(let fallbackStore):
            let appTx: StoreKitAppTransactionInfo? =
                if let prefetchedAppTransaction {
                    prefetchedAppTransaction
                } else {
                    await backend.appTransaction()
                }
            guard reconcileCacheClearIfNeeded() == expectedEpoch else {
                return nil
            }
            let appTxDate: Date? =
                if let appTx, appTx.environment == .production {
                    appTx.originalPurchaseDate
                } else {
                    nil
                }
            let storedDate: Date?
            switch fallbackStore.lookup(.storeKitTrialStartDate) {
            case .found(let date):
                storedDate = date
            case .missing:
                storedDate = nil
            case .undecodable:
                logger.warning(
                    "Corrupt fallback trial start date in SecureKeyValueStore; failing closed."
                )
                return nil
            case .unreadable:
                logger.warning(
                    "Unable to read fallback trial start date from SecureKeyValueStore; trial inactive until readable."
                )
                return nil
            }
            let usableStoredDate: Date? =
                if let storedDate,
                    storedDate == Self.sandboxPlaceholderPurchaseDate
                        || (appTx?.environment != .production
                            && storedDate == appTx?.originalPurchaseDate)
                {
                    nil
                } else {
                    storedDate
                }
            if let appTxDate {
                let earliest = usableStoredDate.map { min($0, appTxDate) } ?? appTxDate
                if storedDate != earliest {
                    _ = fallbackStore.setValue(earliest, for: .storeKitTrialStartDate)
                }
                return earliest
            }
            if let usableStoredDate {
                return usableStoredDate
            }
            guard fallbackStore.setValue(currentTime, for: .storeKitTrialStartDate) else {
                logger.warning(
                    "Unable to persist fallback trial start date; trial inactive until store is writable."
                )
                return nil
            }
            return currentTime

        case .keyValueStore(let store):
            switch store.lookup(.storeKitTrialStartDate) {
            case .found(let storedDate):
                return storedDate
            case .missing:
                break
            case .undecodable:
                logger.warning(
                    "Corrupt trial start date in SecureKeyValueStore; failing closed."
                )
                return nil
            case .unreadable:
                logger.warning(
                    "Unable to read trial start date from SecureKeyValueStore; trial inactive until readable."
                )
                return nil
            }
            guard store.setValue(currentTime, for: .storeKitTrialStartDate) else {
                logger.warning(
                    "Unable to persist trial start date in SecureKeyValueStore; trial inactive until store is writable."
                )
                return nil
            }
            return currentTime
        }
    }

    private func pruneInFlightPurchases(
        at currentTime: Date,
        liveRecords: [StoreKitTransactionRecord]
    ) {
        inFlightPurchasedTransactions = inFlightPurchasedTransactions.filter { _, entry in
            isInFlightValid(entry, at: currentTime, liveRecords: liveRecords)
        }
    }

    private func isInFlightValid(
        _ entry: InFlightPurchase,
        at currentTime: Date,
        liveRecords: [StoreKitTransactionRecord]
    ) -> Bool {
        if invalidatedPurchasedTransactionIDs.contains(entry.transaction.id) {
            return false
        }
        if entry.transaction.revocationDate != nil || entry.transaction.isUpgraded {
            return false
        }
        if let expiration = entry.transaction.expirationDate, expiration <= currentTime {
            return false
        }
        let age = currentTime.timeIntervalSince(entry.recordedAt)
        if age < -60 || age >= Self.inFlightPurchaseTTL {
            return false
        }
        return !isSupersededByLiveRecords(entry.transaction, at: currentTime, liveRecords: liveRecords)
    }

    private func isSupersededByLiveRecords(
        _ transaction: StoreKitTransactionRecord,
        at currentTime: Date,
        liveRecords: [StoreKitTransactionRecord]
    ) -> Bool {
        liveRecords.contains { record in
            guard record.id != transaction.id,
                record.isVerified,
                record.revocationDate == nil,
                !record.isUpgraded,
                !invalidatedPurchasedTransactionIDs.contains(record.id),
                record.expirationDate.map({ $0 > currentTime }) ?? true,
                record.purchaseDate >= transaction.purchaseDate
            else {
                return false
            }
            if record.productID == transaction.productID {
                return true
            }
            if let entryGroup = transaction.subscriptionGroupID,
                let recordGroup = record.subscriptionGroupID,
                entryGroup == recordGroup
            {
                return true
            }
            return false
        }
    }

    private func validateMockProductID(_ productID: String, mock: StoreKitMockBehavior) throws {
        guard
            mock.products.contains(where: { $0.id == productID })
                || configuration.allProductIDs.contains(productID)
        else {
            throw StoreKitPaywallError.unconfiguredProduct(productID)
        }
    }

    #if DEBUG
    private func warnIfUnexpectedProductType(
        _ item: StoreKitProductMetadata,
        configuredKind: StoreKitProduct.Kind
    ) {
        guard let actualType = item.productType else { return }
        switch configuredKind {
        case .lifetime:
            if actualType == .consumable || actualType == .autoRenewable || actualType == .nonRenewable {
                logger.warning(
                    "Lifetime product '\(item.id, privacy: .public)' is configured as Lifetime but StoreKit reports it as \(String(describing: actualType), privacy: .public)."
                )
            }
        case .subscription:
            if actualType == .consumable || actualType == .nonConsumable || actualType == .nonRenewable {
                logger.warning(
                    "Subscription product '\(item.id, privacy: .public)' is configured as Subscription but StoreKit reports it as \(String(describing: actualType), privacy: .public)."
                )
            }
        }
    }
    #endif
}

struct StoreKitMockBehavior: Sendable {
    let products: [StoreKitProduct]
    let snapshot: EntitlementSnapshot
}

private struct MockStoreKitBackend: StoreKitBackend {
    func currentEntitlements() async -> [StoreKitTransactionRecord] { [] }

    func transactionUpdates() -> AsyncStream<StoreKitTransactionRecord> {
        AsyncStream { $0.finish() }
    }

    func appTransaction() async -> StoreKitAppTransactionInfo? { nil }

    func isInBillingGracePeriod(
        for productIDs: Set<String>,
        groupIDs: Set<String>,
        now: Date
    ) async throws -> Bool {
        false
    }

    func products(for ids: Set<String>) async throws -> [StoreKitProductMetadata] { [] }

    #if !os(visionOS)
    func purchase(productID: String) async throws -> StoreKitBackendPurchaseOutcome {
        .userCancelled
    }
    #endif

    #if canImport(UIKit) && !os(watchOS)
    func purchase(
        productID: String,
        confirmIn scene: UIScene
    ) async throws -> StoreKitBackendPurchaseOutcome {
        .userCancelled
    }
    #endif

    func sync() async throws {}
}
#endif
