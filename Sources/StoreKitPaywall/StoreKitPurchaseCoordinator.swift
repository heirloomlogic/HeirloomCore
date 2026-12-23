//
//  StoreKitPurchaseCoordinator.swift
//  StoreKitPaywall
//
//  Observable `@MainActor` coordinator for StoreKit product loading,
//  single-flight purchases, structured UI notices, and `PaywallController`
//  busy-state synchronization.
//

#if canImport(StoreKit)
public import Foundation
public import Observation
public import PaywallCore
import StoreKit
import Synchronization
#if canImport(UIKit) && !os(watchOS)
public import UIKit
#endif

/// Structured user-facing notice surfaced by ``StoreKitPurchaseCoordinator``
/// during product loading or purchase flows.
public enum StoreKitPurchaseNotice: Sendable, Equatable, Hashable {
    /// Purchase is awaiting external approval (for example, Ask to Buy or
    /// Strong Customer Authentication).
    case pendingApproval
    /// StoreKit returned no purchasable metadata for the requested product(s).
    case productUnavailable
    /// Product loading or purchase execution failed with a human-readable
    /// error message.
    case failed(String)

    /// Default human-readable description for display in custom paywall UIs.
    public var message: String {
        switch self {
        case .pendingApproval:
            "Your purchase is pending approval."
        case .productUnavailable:
            "This product is currently unavailable."
        case .failed(let description):
            description
        }
    }
}

/// Observable `@MainActor` coordinator that manages StoreKit product loading,
/// single-flight purchase execution, structured UI notices, and shared busy
/// state with a ``PaywallCore/PaywallController``.
///
/// Use ``init(service:controller:dismissPaywallOnUnlock:)`` in production apps
/// and ``init(controller:dismissPaywallOnUnlock:loadProducts:loadProduct:purchaseProduct:)``
/// in unit tests or SwiftUI previews to drive custom paywall screens without
/// contacting StoreKit UI.
@Observable
@MainActor
public final class StoreKitPurchaseCoordinator {
    /// Coordinated paywall controller receiving entitlement snapshots,
    /// purchase busy-state updates, and optional unlock dismissal.
    public let controller: PaywallController

    /// Loaded StoreKit products, sorted by price ascending then identifier
    /// when loaded from ``StoreKitPaywallService``.
    public private(set) var products: [StoreKitProduct] = []

    /// First loaded product, useful for single-product lifetime paywalls.
    public var primaryProduct: StoreKitProduct? { products.first }

    /// `true` while one or more product metadata requests are in flight.
    public private(set) var isLoadingProducts = false

    /// `true` after at least one product load attempt has finished (whether it
    /// succeeded, returned empty metadata, or failed).
    public private(set) var hasAttemptedProductLoad = false

    /// Identifier of the product currently being purchased through this
    /// coordinator, or `nil` when idle.
    public private(set) var purchasingProductID: String?

    /// Most recent user-facing notice from product loading or purchasing, or
    /// `nil`. Cleared automatically when `controller` unlocks paid/pro access.
    public private(set) var notice: StoreKitPurchaseNotice?

    /// When `true` (default), clears `controller.requestedReason` once a
    /// purchase unlocks access or `controller` transitions from unpaid to
    /// unlocked.
    public var dismissPaywallOnUnlock: Bool

    /// `true` while an in-app purchase is active on `controller`.
    public var isPurchasing: Bool { controller.isPurchasing }

    /// `true` while product loading, entitlement refresh/restore, offer-code
    /// redemption, or a purchase is active.
    public var isBusy: Bool { controller.isBusy || isLoadingProducts }

    private let loadProductsHandler: @Sendable () async throws -> [StoreKitProduct]
    private let loadProductHandler: (@Sendable (String) async throws -> StoreKitProduct)?
    private let purchaseHandler: (@Sendable (String) async throws -> StoreKitPurchaseResult)?
    #if canImport(UIKit) && !os(watchOS)
    private let purchaseInSceneHandler: (@MainActor @Sendable (String, UIScene) async throws -> StoreKitPurchaseResult)?
    #endif

    private let taskRegistry = PurchaseCoordinatorTaskRegistry()
    private nonisolated let snapshotObserverID: UUID

    private var productLoadGeneration: UInt64 = 0
    private var hasLoadedFullCatalog = false
    private var lastCompletedCatalogGeneration: UInt64 = 0
    private var activeAllProductsLoad: ActiveAllProductsLoad?
    private var activeSingleProductLoads: [String: ActiveSingleProductLoad] = [:]
    private var activePurchaseToken: PurchaseToken?

    private struct ActiveAllProductsLoad {
        let generation: UInt64
        let task: Task<[StoreKitProduct], any Error>
        var waiters: Set<UUID>
    }

    private struct ActiveSingleProductLoad {
        let generation: UInt64
        let task: Task<StoreKitProduct, any Error>
        var waiters: Set<UUID>
    }

    /// Creates a purchase coordinator backed by `service` and coordinated with
    /// `controller`.
    ///
    /// - Parameters:
    ///   - service: StoreKit paywall service used to fetch products and run
    ///     purchases.
    ///   - controller: Shared paywall controller kept in sync with purchase
    ///     busy state, entitlement snapshots, and optional unlock dismissal.
    ///   - dismissPaywallOnUnlock: When `true` (default), clears
    ///     `controller.requestedReason` when a purchase unlocks access or
    ///     `controller` transitions from unpaid to unlocked.
    public convenience init(
        service: StoreKitPaywallService,
        controller: PaywallController,
        dismissPaywallOnUnlock: Bool = true
    ) {
        #if os(visionOS)
        let purchaseProduct: (@Sendable (String) async throws -> StoreKitPurchaseResult)? = nil
        #else
        let purchaseProduct: (@Sendable (String) async throws -> StoreKitPurchaseResult)? = { productID in
            try await service.purchase(productID)
        }
        #endif
        #if canImport(UIKit) && !os(watchOS)
        let purchaseInScene: (@MainActor @Sendable (String, UIScene) async throws -> StoreKitPurchaseResult)? = {
            productID, scene in
            try await service.purchase(productID, confirmIn: scene)
        }
        self.init(
            controller: controller,
            dismissPaywallOnUnlock: dismissPaywallOnUnlock,
            loadProductsHandler: { try await service.products() },
            loadProductHandler: { productID in try await service.product(for: productID) },
            purchaseHandler: purchaseProduct,
            purchaseInSceneHandler: purchaseInScene
        )
        #else
        self.init(
            controller: controller,
            dismissPaywallOnUnlock: dismissPaywallOnUnlock,
            loadProductsHandler: { try await service.products() },
            loadProductHandler: { productID in try await service.product(for: productID) },
            purchaseHandler: purchaseProduct
        )
        #endif
    }

    /// Creates a purchase coordinator with injectable product-loading and
    /// purchase closures for deterministic unit tests and SwiftUI previews.
    ///
    /// - Parameters:
    ///   - controller: Shared paywall controller kept in sync with purchase
    ///     busy state, entitlement snapshots, and optional unlock dismissal.
    ///   - dismissPaywallOnUnlock: When `true` (default), clears
    ///     `controller.requestedReason` when a purchase unlocks access or
    ///     `controller` transitions from unpaid to unlocked.
    ///   - loadProducts: Async closure returning available products.
    ///   - loadProduct: Optional async closure fetching a single product by
    ///     identifier. When `nil`, ``loadProduct(id:forceReload:)`` loads via
    ///     `loadProducts` and selects the matching identifier.
    ///   - purchaseProduct: Async closure executing a purchase for a product
    ///     identifier and returning a ``StoreKitPurchaseResult``.
    public convenience init(
        controller: PaywallController,
        dismissPaywallOnUnlock: Bool = true,
        loadProducts: @escaping @Sendable () async throws -> [StoreKitProduct],
        loadProduct: (@Sendable (String) async throws -> StoreKitProduct)? = nil,
        purchaseProduct: @escaping @Sendable (String) async throws -> StoreKitPurchaseResult
    ) {
        #if canImport(UIKit) && !os(watchOS)
        self.init(
            controller: controller,
            dismissPaywallOnUnlock: dismissPaywallOnUnlock,
            loadProductsHandler: loadProducts,
            loadProductHandler: loadProduct,
            purchaseHandler: purchaseProduct,
            purchaseInSceneHandler: nil
        )
        #else
        self.init(
            controller: controller,
            dismissPaywallOnUnlock: dismissPaywallOnUnlock,
            loadProductsHandler: loadProducts,
            loadProductHandler: loadProduct,
            purchaseHandler: purchaseProduct
        )
        #endif
    }

    #if canImport(UIKit) && !os(watchOS)
    private init(
        controller: PaywallController,
        dismissPaywallOnUnlock: Bool,
        loadProductsHandler: @escaping @Sendable () async throws -> [StoreKitProduct],
        loadProductHandler: (@Sendable (String) async throws -> StoreKitProduct)?,
        purchaseHandler: (@Sendable (String) async throws -> StoreKitPurchaseResult)?,
        purchaseInSceneHandler: (@MainActor @Sendable (String, UIScene) async throws -> StoreKitPurchaseResult)?
    ) {
        self.controller = controller
        self.dismissPaywallOnUnlock = dismissPaywallOnUnlock
        self.loadProductsHandler = loadProductsHandler
        self.loadProductHandler = loadProductHandler
        self.purchaseHandler = purchaseHandler
        self.purchaseInSceneHandler = purchaseInSceneHandler
        self.snapshotObserverID = UUID()
        registerSnapshotObserver()
    }
    #else
    private init(
        controller: PaywallController,
        dismissPaywallOnUnlock: Bool,
        loadProductsHandler: @escaping @Sendable () async throws -> [StoreKitProduct],
        loadProductHandler: (@Sendable (String) async throws -> StoreKitProduct)?,
        purchaseHandler: (@Sendable (String) async throws -> StoreKitPurchaseResult)?
    ) {
        self.controller = controller
        self.dismissPaywallOnUnlock = dismissPaywallOnUnlock
        self.loadProductsHandler = loadProductsHandler
        self.loadProductHandler = loadProductHandler
        self.purchaseHandler = purchaseHandler
        self.snapshotObserverID = UUID()
        registerSnapshotObserver()
    }
    #endif

    deinit {
        taskRegistry.cancelAll()
        let observerID = snapshotObserverID
        Task { @MainActor [weak controller] in
            controller?.removeSnapshotObserver(observerID)
            controller?.removeResetObserver(observerID)
        }
    }

    /// Returns the cached ``StoreKitProduct`` matching `id`, if already loaded.
    ///
    /// - Parameter id: StoreKit product identifier.
    /// - Returns: The loaded product metadata, or `nil` if not yet cached.
    public func product(id: String) -> StoreKitProduct? {
        products.first { $0.id == id }
    }

    /// Clears the current ``notice``.
    public func clearNotice() {
        notice = nil
    }

    /// Loads all configured products, returning cached metadata unless
    /// `forceReload` is `true` or no products have been loaded yet.
    ///
    /// Concurrent non-forced calls coalesce onto the active request. Passing
    /// `forceReload: true` cancels any prior in-flight load and starts a fresh
    /// request. Empty results surface ``StoreKitPurchaseNotice/productUnavailable``;
    /// errors surface ``StoreKitPurchaseNotice/failed(_:)`` (or
    /// ``StoreKitPurchaseNotice/productUnavailable`` for missing/unconfigured
    /// StoreKit product errors). Cancellation does not set ``notice``.
    ///
    /// - Parameter forceReload: When `true`, bypasses cached products and
    ///   reloads from the underlying loader.
    /// - Returns: The currently cached ``products`` after the load completes.
    @discardableResult
    public func loadProducts(forceReload: Bool = false) async -> [StoreKitProduct] {
        await loadProductsInternal(forceReload: forceReload).products
    }

    private func loadProductsInternal(
        forceReload: Bool
    ) async -> (products: [StoreKitProduct], completedCurrentLoad: Bool) {
        guard !Task.isCancelled else { return (products, false) }
        if !forceReload, hasLoadedFullCatalog, !products.isEmpty {
            return (products, true)
        }
        let waiterID = UUID()
        if !forceReload, var existing = activeAllProductsLoad {
            existing.waiters.insert(waiterID)
            activeAllProductsLoad = existing
            return await awaitAllProductsTask(
                existing.task,
                waiterID: waiterID,
                generation: existing.generation
            )
        }

        if let previous = activeAllProductsLoad {
            previous.task.cancel()
        }

        productLoadGeneration &+= 1
        let generation = productLoadGeneration
        clearLoadFailureNotice()

        let loader = loadProductsHandler
        let task = Task {
            try await loader()
        }
        activeAllProductsLoad = ActiveAllProductsLoad(
            generation: generation,
            task: task,
            waiters: [waiterID]
        )
        taskRegistry.setAllProductsTask(task, generation: generation)
        updateLoadingProductsFlag()

        return await awaitAllProductsTask(task, waiterID: waiterID, generation: generation)
    }

    /// Loads metadata for a single `productID`, returning a cached match unless
    /// `forceReload` is `true` or the product is not yet cached.
    ///
    /// When no dedicated single-product loader was injected, falls back to
    /// ``loadProducts(forceReload:)`` and selects `productID`, setting
    /// ``StoreKitPurchaseNotice/productUnavailable`` if the identifier is
    /// absent from the loaded catalog.
    ///
    /// - Parameters:
    ///   - productID: StoreKit product identifier to load.
    ///   - forceReload: When `true`, reloads metadata even if `productID` is
    ///     already cached.
    /// - Returns: The loaded ``StoreKitProduct``, or `nil` if unavailable,
    ///   cancelled, or failed.
    @discardableResult
    public func loadProduct(id productID: String, forceReload: Bool = false) async -> StoreKitProduct? {
        guard !Task.isCancelled else { return product(id: productID) }
        if !forceReload, let cached = product(id: productID) {
            return cached
        }

        guard let singleLoader = loadProductHandler else {
            let loadResult = await loadProductsInternal(forceReload: forceReload)
            let matched = product(id: productID)
            if matched == nil, loadResult.completedCurrentLoad, !Task.isCancelled, notice == nil {
                notice = .productUnavailable
            }
            return matched
        }

        let waiterID = UUID()
        if !forceReload, var existing = activeSingleProductLoads[productID] {
            existing.waiters.insert(waiterID)
            activeSingleProductLoads[productID] = existing
            return await awaitSingleProductTask(
                existing.task,
                productID: productID,
                waiterID: waiterID,
                generation: existing.generation
            )
        }

        if let previous = activeSingleProductLoads[productID] {
            previous.task.cancel()
        }

        productLoadGeneration &+= 1
        let generation = productLoadGeneration
        clearLoadFailureNotice()

        let task = Task {
            try await singleLoader(productID)
        }
        activeSingleProductLoads[productID] = ActiveSingleProductLoad(
            generation: generation,
            task: task,
            waiters: [waiterID]
        )
        taskRegistry.setSingleProductTask(task, productID: productID, generation: generation)
        updateLoadingProductsFlag()

        return await awaitSingleProductTask(
            task,
            productID: productID,
            waiterID: waiterID,
            generation: generation
        )
    }

    /// Runs a single-flight StoreKit purchase for `productID`, coordinating
    /// busy state, notices, and entitlement updates with ``controller``.
    ///
    /// Clears ``notice`` and ``PaywallCore/PaywallController/error`` once
    /// purchasing begins. Returns `nil` immediately without clearing
    /// ``notice`` or ``PaywallCore/PaywallController/error`` or starting a
    /// purchase when the current task is cancelled or another purchase,
    /// offer-code redemption, or restore is already active on ``controller``.
    ///
    /// - Parameter productID: Configured StoreKit product identifier to buy.
    /// - Returns: The ``StoreKitPurchaseResult`` on `.purchased`, `.pending`,
    ///   or `.userCancelled`, or `nil` if rejected by the busy guard,
    ///   cancelled by task cancellation / reset, or failed.
    @available(visionOS, unavailable, message: "Use purchase(_:confirmIn:) on visionOS.")
    @discardableResult
    public func purchase(_ productID: String) async -> StoreKitPurchaseResult? {
        #if os(visionOS)
        fatalError("Use purchase(_:confirmIn:) on visionOS.")
        #else
        guard let purchaseHandler else { return nil }
        return await performPurchase(productID: productID) {
            try await purchaseHandler(productID)
        }
        #endif
    }

    /// Runs a single-flight StoreKit purchase for a previously loaded
    /// ``StoreKitProduct``.
    ///
    /// - Parameter product: Loaded product metadata to purchase.
    /// - Returns: The ``StoreKitPurchaseResult`` or `nil` when blocked,
    ///   cancelled, or failed.
    @available(visionOS, unavailable, message: "Use purchase(_:confirmIn:) on visionOS.")
    @discardableResult
    public func purchase(_ product: StoreKitProduct) async -> StoreKitPurchaseResult? {
        await purchase(product.id)
    }

    /// Synchronously claims single-flight purchase busy state and launches a
    /// purchase task for `productID`, closing the single-turn `MainActor` window
    /// before an `async` ``purchase(_:)`` task begins executing.
    ///
    /// Sets ``isPurchasing``, ``purchasingProductID``, ``isBusy``,
    /// ``PaywallCore/PaywallController/isPurchasing``, and
    /// ``PaywallCore/PaywallController/isBusy`` synchronously and clears
    /// ``notice`` and ``PaywallCore/PaywallController/error`` before returning
    /// the launched `Task`. Returns `nil` immediately without clearing
    /// ``notice`` or ``PaywallCore/PaywallController/error`` or starting a
    /// purchase when the current task is cancelled or another purchase,
    /// offer-code redemption, or restore is already active on ``controller``.
    ///
    /// - Parameter productID: Configured StoreKit product identifier to buy.
    /// - Returns: The launched purchase task, or `nil` when rejected by
    ///   cancellation, busy-state mutual exclusion, or unavailable handler.
    @available(visionOS, unavailable, message: "Use startPurchase(_:confirmIn:) on visionOS.")
    @discardableResult
    public func startPurchase(_ productID: String) -> Task<StoreKitPurchaseResult?, Never>? {
        #if os(visionOS)
        fatalError("Use startPurchase(_:confirmIn:) on visionOS.")
        #else
        guard let purchaseHandler else { return nil }
        return launchPurchase(productID: productID) {
            try await purchaseHandler(productID)
        }
        #endif
    }

    /// Synchronously claims single-flight purchase busy state and launches a
    /// purchase task for a previously loaded ``StoreKitProduct``.
    ///
    /// - Parameter product: Loaded product metadata to purchase.
    /// - Returns: The launched purchase task, or `nil` when rejected by
    ///   cancellation, busy-state mutual exclusion, or unavailable handler.
    @available(visionOS, unavailable, message: "Use startPurchase(_:confirmIn:) on visionOS.")
    @discardableResult
    public func startPurchase(_ product: StoreKitProduct) -> Task<StoreKitPurchaseResult?, Never>? {
        startPurchase(product.id)
    }

    #if canImport(UIKit) && !os(watchOS)
    /// Runs a single-flight StoreKit purchase for `productID` confirmed in
    /// `scene`, coordinating busy state, notices, and entitlement updates with
    /// ``controller``.
    ///
    /// Clears ``notice`` and ``PaywallCore/PaywallController/error`` once
    /// purchasing begins. Returns `nil` immediately without clearing
    /// ``notice`` or ``PaywallCore/PaywallController/error`` or starting a
    /// purchase when the current task is cancelled or another purchase,
    /// offer-code redemption, or restore is already active on ``controller``.
    ///
    /// - Parameters:
    ///   - productID: Configured StoreKit product identifier to buy.
    ///   - scene: Active `UIScene` confirming the StoreKit purchase sheet.
    /// - Returns: The ``StoreKitPurchaseResult`` or `nil` when blocked,
    ///   cancelled, or failed.
    @discardableResult
    public func purchase(
        _ productID: String,
        confirmIn scene: UIScene
    ) async -> StoreKitPurchaseResult? {
        guard let execute = scenePurchaseExecutor(productID: productID, confirmIn: scene) else { return nil }
        return await performPurchase(productID: productID, execute: execute)
    }

    /// Runs a single-flight StoreKit purchase for a previously loaded
    /// ``StoreKitProduct`` confirmed in `scene`.
    ///
    /// - Parameters:
    ///   - product: Loaded product metadata to purchase.
    ///   - scene: Active `UIScene` confirming the StoreKit purchase sheet.
    /// - Returns: The ``StoreKitPurchaseResult`` or `nil` when blocked,
    ///   cancelled, or failed.
    @discardableResult
    public func purchase(
        _ product: StoreKitProduct,
        confirmIn scene: UIScene
    ) async -> StoreKitPurchaseResult? {
        await purchase(product.id, confirmIn: scene)
    }

    /// Synchronously claims single-flight purchase busy state and launches a
    /// purchase task for `productID` confirmed in `scene`, closing the
    /// single-turn `MainActor` window before an `async`
    /// ``purchase(_:confirmIn:)`` task begins executing.
    ///
    /// Clears ``notice`` and ``PaywallCore/PaywallController/error`` before
    /// returning the launched `Task`. Returns `nil` immediately without
    /// clearing ``notice`` or ``PaywallCore/PaywallController/error`` or
    /// starting a purchase when the current task is cancelled or another
    /// purchase, offer-code redemption, or restore is already active on
    /// ``controller``.
    ///
    /// - Parameters:
    ///   - productID: Configured StoreKit product identifier to buy.
    ///   - scene: Active `UIScene` confirming the StoreKit purchase sheet.
    /// - Returns: The launched purchase task, or `nil` when rejected by
    ///   cancellation, busy-state mutual exclusion, or unavailable handler.
    @discardableResult
    public func startPurchase(
        _ productID: String,
        confirmIn scene: UIScene
    ) -> Task<StoreKitPurchaseResult?, Never>? {
        guard let execute = scenePurchaseExecutor(productID: productID, confirmIn: scene) else { return nil }
        return launchPurchase(productID: productID, execute: execute)
    }

    /// Synchronously claims single-flight purchase busy state and launches a
    /// purchase task for a previously loaded ``StoreKitProduct`` confirmed in
    /// `scene`.
    ///
    /// - Parameters:
    ///   - product: Loaded product metadata to purchase.
    ///   - scene: Active `UIScene` confirming the StoreKit purchase sheet.
    /// - Returns: The launched purchase task, or `nil` when rejected by
    ///   cancellation, busy-state mutual exclusion, or unavailable handler.
    @discardableResult
    public func startPurchase(
        _ product: StoreKitProduct,
        confirmIn scene: UIScene
    ) -> Task<StoreKitPurchaseResult?, Never>? {
        startPurchase(product.id, confirmIn: scene)
    }
    #endif

    // MARK: - Internals

    #if canImport(UIKit) && !os(watchOS)
    private func scenePurchaseExecutor(
        productID: String,
        confirmIn scene: UIScene
    ) -> (@MainActor @Sendable () async throws -> StoreKitPurchaseResult)? {
        if let purchaseInSceneHandler {
            return { try await purchaseInSceneHandler(productID, scene) }
        }
        guard let purchaseHandler else { return nil }
        return { try await purchaseHandler(productID) }
    }
    #endif

    private func registerSnapshotObserver() {
        controller.addSnapshotObserver(id: snapshotObserverID) { [weak self] previous, current in
            guard let self else { return }
            let wasUnlocked = previous.isPaid || previous.isPro
            let isUnlocked = current.isPaid || current.isPro
            let gainedUnlock = (!wasUnlocked && isUnlocked) || (!previous.isPaid && current.isPaid)
            if isUnlocked {
                self.notice = nil
            }
            if self.dismissPaywallOnUnlock,
                gainedUnlock,
                self.controller.requestedReason != nil
            {
                self.controller.requestedReason = nil
            }
        }
        controller.addResetObserver(id: snapshotObserverID) { [weak self] in
            guard let self else { return }
            self.activePurchaseToken = nil
            self.purchasingProductID = nil
        }
    }

    private func awaitAllProductsTask(
        _ task: Task<[StoreKitProduct], any Error>,
        waiterID: UUID,
        generation: UInt64
    ) async -> (products: [StoreKitProduct], completedCurrentLoad: Bool) {
        await withTaskCancellationHandler {
            let result = await task.result
            if Task.isCancelled {
                cancelAllProductsWaiter(waiterID: waiterID, generation: generation)
                return (products, false)
            }
            guard settleAllProductsLoad(generation: generation) else {
                return (products, generation == lastCompletedCatalogGeneration)
            }

            switch result {
            case .success(let loaded):
                hasAttemptedProductLoad = true
                products = loaded
                hasLoadedFullCatalog = !loaded.isEmpty
                lastCompletedCatalogGeneration = generation
                if loaded.isEmpty {
                    setUnavailableNoticeIfAllowed()
                } else {
                    clearLoadFailureNotice()
                }
                return (products, true)
            case .failure(let error):
                handleLoadError(error)
                return (products, false)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAllProductsWaiter(waiterID: waiterID, generation: generation)
            }
        }
    }

    private func awaitSingleProductTask(
        _ task: Task<StoreKitProduct, any Error>,
        productID: String,
        waiterID: UUID,
        generation: UInt64
    ) async -> StoreKitProduct? {
        await withTaskCancellationHandler {
            let result = await task.result
            if Task.isCancelled {
                cancelSingleProductWaiter(productID: productID, waiterID: waiterID, generation: generation)
                return product(id: productID)
            }
            guard settleSingleProductLoad(productID: productID, generation: generation) else {
                return product(id: productID)
            }

            switch result {
            case .success(let loaded):
                hasAttemptedProductLoad = true
                upsertProduct(loaded)
                clearLoadFailureNotice()
                return loaded
            case .failure(let error):
                handleLoadError(error)
                return nil
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSingleProductWaiter(productID: productID, waiterID: waiterID, generation: generation)
            }
        }
    }

    private func settleAllProductsLoad(generation: UInt64) -> Bool {
        guard let current = activeAllProductsLoad, current.generation == generation else {
            return false
        }
        activeAllProductsLoad = nil
        taskRegistry.clearAllProductsTask(matching: generation)
        updateLoadingProductsFlag()
        return true
    }

    private func cancelAllProductsWaiter(waiterID: UUID, generation: UInt64) {
        guard var current = activeAllProductsLoad,
            current.generation == generation,
            current.waiters.remove(waiterID) != nil
        else { return }
        if current.waiters.isEmpty {
            current.task.cancel()
            activeAllProductsLoad = nil
            taskRegistry.clearAllProductsTask(matching: generation)
        } else {
            activeAllProductsLoad = current
        }
        updateLoadingProductsFlag()
    }

    private func settleSingleProductLoad(productID: String, generation: UInt64) -> Bool {
        guard let current = activeSingleProductLoads[productID], current.generation == generation else {
            return false
        }
        activeSingleProductLoads.removeValue(forKey: productID)
        taskRegistry.clearSingleProductTask(productID: productID, matching: generation)
        updateLoadingProductsFlag()
        return true
    }

    private func cancelSingleProductWaiter(productID: String, waiterID: UUID, generation: UInt64) {
        guard var current = activeSingleProductLoads[productID],
            current.generation == generation,
            current.waiters.remove(waiterID) != nil
        else { return }
        if current.waiters.isEmpty {
            current.task.cancel()
            activeSingleProductLoads.removeValue(forKey: productID)
            taskRegistry.clearSingleProductTask(productID: productID, matching: generation)
        } else {
            activeSingleProductLoads[productID] = current
        }
        updateLoadingProductsFlag()
    }

    private func updateLoadingProductsFlag() {
        isLoadingProducts = activeAllProductsLoad != nil || !activeSingleProductLoads.isEmpty
    }

    private func upsertProduct(_ loaded: StoreKitProduct) {
        if let index = products.firstIndex(where: { $0.id == loaded.id }) {
            products[index] = loaded
        } else {
            products.append(loaded)
        }
        products.sort { lhs, rhs in
            if lhs.price != rhs.price { return lhs.price < rhs.price }
            return lhs.id < rhs.id
        }
    }

    private func clearLoadFailureNotice() {
        switch notice {
        case .productUnavailable, .failed:
            notice = nil
        case .pendingApproval, nil:
            break
        }
    }

    private func setUnavailableNoticeIfAllowed() {
        guard notice != .pendingApproval else { return }
        notice = .productUnavailable
    }

    private func handleLoadError(_ error: any Error) {
        if isCancellationError(error) {
            return
        }
        hasAttemptedProductLoad = true
        if isProductUnavailableError(error) {
            setUnavailableNoticeIfAllowed()
        } else if notice != .pendingApproval {
            notice = .failed(error.localizedDescription)
        }
    }

    private func beginPurchaseIfAllowed(productID: String) -> PurchaseToken? {
        guard !Task.isCancelled else { return nil }
        guard let token = controller.beginPurchasing() else {
            return nil
        }
        activePurchaseToken = token
        purchasingProductID = productID
        notice = nil
        return token
    }

    private func performPurchase(
        productID: String,
        execute: @MainActor () async throws -> StoreKitPurchaseResult
    ) async -> StoreKitPurchaseResult? {
        guard let token = beginPurchaseIfAllowed(productID: productID) else {
            return nil
        }
        return await completePurchase(token: token, execute: execute)
    }

    private func launchPurchase(
        productID: String,
        execute: @escaping @MainActor @Sendable () async throws -> StoreKitPurchaseResult
    ) -> Task<StoreKitPurchaseResult?, Never>? {
        guard let token = beginPurchaseIfAllowed(productID: productID) else {
            return nil
        }
        let controller = self.controller
        return Task { @MainActor [weak self, weak controller] in
            guard let self else {
                _ = controller?.endPurchasing(token)
                return nil
            }
            return await self.completePurchase(token: token, execute: execute)
        }
    }

    private func completePurchase(
        token: PurchaseToken,
        execute: @MainActor () async throws -> StoreKitPurchaseResult
    ) async -> StoreKitPurchaseResult? {
        defer {
            _ = controller.endPurchasing(token)
            if activePurchaseToken == token {
                activePurchaseToken = nil
                purchasingProductID = nil
            }
        }

        guard controller.isActivePurchase(token), !Task.isCancelled else {
            return nil
        }

        do {
            let result = try await execute()
            guard controller.isActivePurchase(token) else {
                return nil
            }
            switch result {
            case .purchased(let snapshot):
                guard
                    controller.applyPurchasedSnapshot(
                        snapshot,
                        for: token,
                        dismissIfUnlocked: dismissPaywallOnUnlock
                    )
                else {
                    return nil
                }
                notice = nil
                return .purchased(snapshot)
            case .pending:
                notice = .pendingApproval
                return .pending
            case .userCancelled:
                notice = nil
                return .userCancelled
            }
        } catch {
            guard controller.isActivePurchase(token) else {
                return nil
            }
            if Task.isCancelled {
                notice = nil
                return nil
            }
            if isCancellationError(error) {
                notice = nil
                return .userCancelled
            }
            if isProductUnavailableError(error) {
                notice = .productUnavailable
            } else {
                notice = .failed(error.localizedDescription)
            }
            return nil
        }
    }

    private func isCancellationError(_ error: any Error) -> Bool {
        Task.isCancelled
            || RedeemCodeCancellation.isCancellation(error)
            || (error as? URLError)?.code == .cancelled
    }

    private func isProductUnavailableError(_ error: any Error) -> Bool {
        if let purchaseError = error as? Product.PurchaseError, purchaseError == .productUnavailable {
            return true
        }
        guard let storeKitPaywallError = error as? StoreKitPaywallError else { return false }
        switch storeKitPaywallError {
        case .productNotFound, .unconfiguredProduct:
            return true
        case .unverifiedTransaction, .unknownPurchaseResult:
            return false
        }
    }
}

private final class PurchaseCoordinatorTaskRegistry: Sendable {
    private struct State {
        var allProducts: (generation: UInt64, task: Task<[StoreKitProduct], any Error>)?
        var singleProducts: [String: (generation: UInt64, task: Task<StoreKitProduct, any Error>)] = [:]
    }

    private let state = Mutex(State())

    func setAllProductsTask(_ task: Task<[StoreKitProduct], any Error>, generation: UInt64) {
        let previous = state.withLock { state -> Task<[StoreKitProduct], any Error>? in
            let prev = state.allProducts?.task
            state.allProducts = (generation, task)
            return prev
        }
        previous?.cancel()
    }

    func clearAllProductsTask(matching generation: UInt64) {
        state.withLock { state in
            if state.allProducts?.generation == generation {
                state.allProducts = nil
            }
        }
    }

    func setSingleProductTask(
        _ task: Task<StoreKitProduct, any Error>,
        productID: String,
        generation: UInt64
    ) {
        let previous = state.withLock { state -> Task<StoreKitProduct, any Error>? in
            let prev = state.singleProducts[productID]?.task
            state.singleProducts[productID] = (generation, task)
            return prev
        }
        previous?.cancel()
    }

    func clearSingleProductTask(productID: String, matching generation: UInt64) {
        state.withLock { state in
            if state.singleProducts[productID]?.generation == generation {
                state.singleProducts.removeValue(forKey: productID)
            }
        }
    }

    func cancelAll() {
        let (allTask, singleTasks) = state.withLock { state in
            let all = state.allProducts?.task
            state.allProducts = nil
            let singles = Array(state.singleProducts.values.map(\.task))
            state.singleProducts.removeAll()
            return (all, singles)
        }
        allTask?.cancel()
        for task in singleTasks {
            task.cancel()
        }
    }
}
#endif
