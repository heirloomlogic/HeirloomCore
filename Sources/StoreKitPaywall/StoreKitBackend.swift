//
//  StoreKitBackend.swift
//  StoreKitPaywall
//

#if canImport(StoreKit)
import Foundation
import StoreKit

#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Normalized transaction payload bridging `StoreKit.Transaction` to a
/// unit-testable boundary.
struct StoreKitTransactionRecord: Sendable {
    let id: UInt64
    let productID: String
    let productType: StoreKitProductType?
    let subscriptionGroupID: String?
    let purchaseDate: Date
    let expirationDate: Date?
    let revocationDate: Date?
    let isUpgraded: Bool
    let isIntroductoryFreeTrial: Bool
    let isVerified: Bool
    let verificationFailureReason: String?
    let finish: @Sendable () async -> Void

    init(
        id: UInt64,
        productID: String,
        productType: StoreKitProductType? = nil,
        subscriptionGroupID: String? = nil,
        purchaseDate: Date,
        expirationDate: Date? = nil,
        revocationDate: Date? = nil,
        isUpgraded: Bool = false,
        isIntroductoryFreeTrial: Bool = false,
        isVerified: Bool = true,
        verificationFailureReason: String? = nil,
        finish: @escaping @Sendable () async -> Void = {}
    ) {
        self.id = id
        self.productID = productID
        self.productType = productType
        self.subscriptionGroupID = subscriptionGroupID
        self.purchaseDate = purchaseDate
        self.expirationDate = expirationDate
        self.revocationDate = revocationDate
        self.isUpgraded = isUpgraded
        self.isIntroductoryFreeTrial = isIntroductoryFreeTrial
        self.isVerified = isVerified
        self.verificationFailureReason = verificationFailureReason
        self.finish = finish
    }
}

/// App Store signing environment reported by `AppTransaction.environment`.
enum StoreKitAppEnvironment: String, Sendable, Equatable, Hashable {
    case production
    case sandbox
    case xcode
}

/// Platform where the user originally acquired the app according to
/// `AppTransaction.originalPlatform`.
enum StoreKitOriginalPlatform: String, Sendable, Equatable, Hashable {
    case iOS
    case macOS
    case tvOS
    case visionOS
    case unknown

    init(rawPlatform: String) {
        self = StoreKitOriginalPlatform(rawValue: rawPlatform) ?? .unknown
    }
}

/// Verified app-level receipt metadata extracted from `AppTransaction.shared`.
struct StoreKitAppTransactionInfo: Sendable, Equatable {
    let originalPurchaseDate: Date
    let originalAppVersion: String
    let environment: StoreKitAppEnvironment
    let originalPlatform: StoreKitOriginalPlatform?
    let revocationDate: Date?

    init(
        originalPurchaseDate: Date,
        originalAppVersion: String,
        environment: StoreKitAppEnvironment = .production,
        originalPlatform: StoreKitOriginalPlatform? = nil,
        revocationDate: Date? = nil
    ) {
        self.originalPurchaseDate = originalPurchaseDate
        self.originalAppVersion = originalAppVersion
        self.environment = environment
        self.originalPlatform = originalPlatform
        self.revocationDate = revocationDate
    }
}

/// StoreKit `Product.ProductType` classification mapped for configuration checks.
enum StoreKitProductType: Sendable, Equatable {
    case consumable
    case nonConsumable
    case autoRenewable
    case nonRenewable
    case unknown
}

/// Raw StoreKit product metadata returned before classifying `.lifetime` vs
/// `.subscription`.
struct StoreKitProductMetadata: Sendable, Equatable {
    let id: String
    let displayName: String
    let description: String
    let displayPrice: String
    let price: Decimal
    let currencyCode: String?
    let productType: StoreKitProductType?
    let subscriptionPeriod: StoreKitProduct.SubscriptionPeriod?
    let introductoryOffer: StoreKitProduct.IntroductoryOffer?
    let isEligibleForIntroductoryOffer: Bool

    init(
        id: String,
        displayName: String,
        description: String,
        displayPrice: String,
        price: Decimal,
        currencyCode: String? = nil,
        productType: StoreKitProductType? = nil,
        subscriptionPeriod: StoreKitProduct.SubscriptionPeriod? = nil,
        introductoryOffer: StoreKitProduct.IntroductoryOffer? = nil,
        isEligibleForIntroductoryOffer: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.displayPrice = displayPrice
        self.price = price
        self.currencyCode = currencyCode
        self.productType = productType
        self.subscriptionPeriod = subscriptionPeriod
        self.introductoryOffer = introductoryOffer
        self.isEligibleForIntroductoryOffer = isEligibleForIntroductoryOffer
    }
}

/// Outcome of a backend purchase request.
enum StoreKitBackendPurchaseOutcome: Sendable {
    case success(StoreKitTransactionRecord)
    case pending
    case userCancelled
    case unknown
}

/// Internal StoreKit 2 seam allowing deterministic, hermetic unit testing.
protocol StoreKitBackend: Sendable {
    func currentEntitlements() async -> [StoreKitTransactionRecord]
    func transactionUpdates() -> AsyncStream<StoreKitTransactionRecord>
    func subscriptionStatusUpdates() -> AsyncStream<Void>
    func appTransaction() async -> StoreKitAppTransactionInfo?
    func isInBillingGracePeriod(
        for productIDs: Set<String>,
        groupIDs: Set<String>,
        now: Date
    ) async throws -> Bool
    func products(for ids: Set<String>) async throws -> [StoreKitProductMetadata]
    #if !os(visionOS)
    func purchase(productID: String) async throws -> StoreKitBackendPurchaseOutcome
    #endif
    #if canImport(UIKit) && !os(watchOS)
    func purchase(
        productID: String,
        confirmIn scene: UIScene
    ) async throws -> StoreKitBackendPurchaseOutcome
    #endif
    func sync() async throws
}

extension StoreKitBackend {
    func subscriptionStatusUpdates() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
}

/// Production StoreKit 2 backend speaking directly to Apple's `StoreKit` APIs.
actor LiveStoreKitBackend: StoreKitBackend {
    private var cachedProducts: [String: Product] = [:]
    private var cachedStorefrontID: String?
    private var productCacheEpoch: UInt64 = 0

    func currentEntitlements() async -> [StoreKitTransactionRecord] {
        var records: [StoreKitTransactionRecord] = []
        for await result in Transaction.currentEntitlements {
            records.append(Self.record(from: result))
        }
        return records
    }

    nonisolated func transactionUpdates() -> AsyncStream<StoreKitTransactionRecord> {
        AsyncStream { continuation in
            let task = Task {
                if !Task.isCancelled {
                    for await result in Transaction.unfinished {
                        if Task.isCancelled { break }
                        continuation.yield(Self.record(from: result))
                    }
                }
                if !Task.isCancelled {
                    for await result in Transaction.updates {
                        if Task.isCancelled { break }
                        continuation.yield(Self.record(from: result))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    nonisolated func subscriptionStatusUpdates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                if !Task.isCancelled {
                    for await _ in Product.SubscriptionInfo.Status.updates {
                        if Task.isCancelled { break }
                        continuation.yield(())
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func appTransaction() async -> StoreKitAppTransactionInfo? {
        guard let result = try? await AppTransaction.shared else { return nil }
        switch result {
        case .verified(let appTransaction):
            let rawPlatform: String
            if #available(iOS 18.4, macOS 15.4, tvOS 18.4, watchOS 11.4, visionOS 2.4, *) {
                rawPlatform = appTransaction.originalPlatform.rawValue
            } else {
                rawPlatform = appTransaction.originalPlatformStringRepresentation
            }
            let revocationDate: Date?
            #if compiler(>=6.4)
            revocationDate = appTransaction.revocationDate
            #else
            revocationDate = Self.extractAppRevocationDate(from: appTransaction.jsonRepresentation)
            #endif
            return StoreKitAppTransactionInfo(
                originalPurchaseDate: appTransaction.originalPurchaseDate,
                originalAppVersion: appTransaction.originalAppVersion,
                environment: Self.environment(from: appTransaction.environment),
                originalPlatform: StoreKitOriginalPlatform(rawPlatform: rawPlatform),
                revocationDate: revocationDate
            )
        case .unverified:
            return nil
        }
    }

    func isInBillingGracePeriod(
        for productIDs: Set<String>,
        groupIDs: Set<String>,
        now: Date
    ) async throws -> Bool {
        guard !productIDs.isEmpty, !groupIDs.isEmpty else { return false }
        var firstError: (any Error)?
        for groupID in groupIDs {
            do {
                let statuses = try await Product.SubscriptionInfo.status(for: groupID)
                for status in statuses where status.state == .inGracePeriod {
                    if case .verified(let transaction) = status.transaction,
                        case .verified(let renewalInfo) = status.renewalInfo,
                        productIDs.contains(transaction.productID),
                        transaction.revocationDate == nil,
                        !transaction.isUpgraded,
                        renewalInfo.gracePeriodExpirationDate.map({ $0 > now }) ?? true
                    {
                        return true
                    }
                }
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
        return false
    }

    func products(for ids: Set<String>) async throws -> [StoreKitProductMetadata] {
        guard !ids.isEmpty else { return [] }
        let storeProducts = try await resolvedProducts(for: ids)
        var results: [StoreKitProductMetadata] = []
        var eligibilityByGroupID: [String: Bool] = [:]
        results.reserveCapacity(storeProducts.count)
        for product in storeProducts {
            let rawCode = product.priceFormatStyle.currencyCode
            let currencyCode = rawCode.isEmpty ? nil : rawCode
            let isEligible: Bool
            if let subscription = product.subscription {
                if let cached = eligibilityByGroupID[subscription.subscriptionGroupID] {
                    isEligible = cached
                } else {
                    let eligible = await subscription.isEligibleForIntroOffer
                    eligibilityByGroupID[subscription.subscriptionGroupID] = eligible
                    isEligible = eligible
                }
            } else {
                isEligible = false
            }
            results.append(
                StoreKitProductMetadata(
                    id: product.id,
                    displayName: product.displayName,
                    description: product.description,
                    displayPrice: product.displayPrice,
                    price: product.price,
                    currencyCode: currencyCode,
                    productType: Self.productType(from: product.type),
                    subscriptionPeriod: product.subscription.map {
                        Self.period(from: $0.subscriptionPeriod)
                    },
                    introductoryOffer: product.subscription?.introductoryOffer.map {
                        Self.introductoryOffer(from: $0)
                    },
                    isEligibleForIntroductoryOffer: isEligible
                )
            )
        }
        return results
    }

    #if !os(visionOS)
    func purchase(productID: String) async throws -> StoreKitBackendPurchaseOutcome {
        let product = try await resolvedProduct(for: productID)
        return Self.purchaseOutcome(for: try await product.purchase())
    }
    #endif

    #if canImport(UIKit) && !os(watchOS)
    func purchase(
        productID: String,
        confirmIn scene: UIScene
    ) async throws -> StoreKitBackendPurchaseOutcome {
        let product = try await resolvedProduct(for: productID)
        return Self.purchaseOutcome(for: try await product.purchase(confirmIn: scene))
    }
    #endif

    private func resolvedProduct(for productID: String) async throws -> Product {
        let storeProducts = try await resolvedProducts(for: [productID])
        guard let product = storeProducts.first else {
            throw StoreKitPaywallError.productNotFound(productID)
        }
        return product
    }

    private static func purchaseOutcome(
        for result: Product.PurchaseResult
    ) -> StoreKitBackendPurchaseOutcome {
        switch result {
        case .success(let verification):
            .success(record(from: verification))
        case .pending:
            .pending
        case .userCancelled:
            .userCancelled
        @unknown default:
            .unknown
        }
    }

    func sync() async throws {
        try await AppStore.sync()
        cachedProducts.removeAll()
        cachedStorefrontID = nil
        productCacheEpoch &+= 1
    }

    private func resolvedProducts(for ids: Set<String>) async throws -> [Product] {
        var lastFetchedByID: [String: Product] = [:]
        var latestSameStorefrontFetch: [String: Product] = [:]
        var lastStorefrontID: String? = cachedStorefrontID
        var lastEpoch: UInt64 = productCacheEpoch
        for _ in 0..<4 {
            try Task.checkCancellation()
            let storefrontID = (await Storefront.current)?.id
            try Task.checkCancellation()
            if storefrontID != cachedStorefrontID {
                cachedProducts.removeAll()
                lastFetchedByID.removeAll()
                latestSameStorefrontFetch.removeAll()
                cachedStorefrontID = storefrontID
                productCacheEpoch &+= 1
            }
            if storefrontID != lastStorefrontID {
                latestSameStorefrontFetch.removeAll()
                lastStorefrontID = storefrontID
            }
            if productCacheEpoch != lastEpoch {
                lastFetchedByID.removeAll()
                lastEpoch = productCacheEpoch
            }
            let missing = ids.filter { cachedProducts[$0] == nil }
            if !missing.isEmpty {
                let fetchEpoch = productCacheEpoch
                let fetched = try await Product.products(for: missing)
                try Task.checkCancellation()
                guard cachedStorefrontID == storefrontID else {
                    lastFetchedByID.removeAll()
                    latestSameStorefrontFetch.removeAll()
                    lastStorefrontID = cachedStorefrontID
                    lastEpoch = productCacheEpoch
                    continue
                }
                for product in fetched {
                    latestSameStorefrontFetch[product.id] = product
                }
                guard productCacheEpoch == fetchEpoch else {
                    lastFetchedByID.removeAll()
                    lastEpoch = productCacheEpoch
                    continue
                }
                for product in fetched {
                    cachedProducts[product.id] = product
                    lastFetchedByID[product.id] = product
                }
            }
            return ids.compactMap { cachedProducts[$0] }
        }
        return ids.compactMap { cachedProducts[$0] ?? lastFetchedByID[$0] ?? latestSameStorefrontFetch[$0] }
    }

    private static func environment(
        from environment: StoreKit.AppStore.Environment
    ) -> StoreKitAppEnvironment {
        switch environment {
        case .production:
            .production
        case .sandbox:
            .sandbox
        case .xcode:
            .xcode
        default:
            .sandbox
        }
    }

    private static func record(
        from result: VerificationResult<Transaction>
    ) -> StoreKitTransactionRecord {
        switch result {
        case .verified(let transaction):
            let isIntroTrial = transaction.offer?.paymentMode == .freeTrial
            return StoreKitTransactionRecord(
                id: transaction.id,
                productID: transaction.productID,
                productType: Self.productType(from: transaction.productType),
                subscriptionGroupID: transaction.subscriptionGroupID,
                purchaseDate: transaction.purchaseDate,
                expirationDate: transaction.expirationDate,
                revocationDate: transaction.revocationDate,
                isUpgraded: transaction.isUpgraded,
                isIntroductoryFreeTrial: isIntroTrial,
                isVerified: true,
                finish: { await transaction.finish() }
            )
        case .unverified(let transaction, let error):
            return StoreKitTransactionRecord(
                id: transaction.id,
                productID: transaction.productID,
                productType: Self.productType(from: transaction.productType),
                subscriptionGroupID: transaction.subscriptionGroupID,
                purchaseDate: transaction.purchaseDate,
                expirationDate: transaction.expirationDate,
                revocationDate: transaction.revocationDate,
                isUpgraded: transaction.isUpgraded,
                isIntroductoryFreeTrial: false,
                isVerified: false,
                verificationFailureReason: error.localizedDescription
            )
        }
    }

    private static func introductoryOffer(
        from offer: Product.SubscriptionOffer
    ) -> StoreKitProduct.IntroductoryOffer {
        let paymentMode: StoreKitProduct.IntroductoryOffer.PaymentMode =
            switch offer.paymentMode {
            case .freeTrial:
                .freeTrial
            case .payAsYouGo:
                .payAsYouGo
            case .payUpFront:
                .payUpFront
            default:
                .unknown
            }
        return StoreKitProduct.IntroductoryOffer(
            paymentMode: paymentMode,
            displayPrice: offer.displayPrice,
            price: offer.price,
            period: period(from: offer.period),
            periodCount: offer.periodCount
        )
    }

    private static func period(
        from period: Product.SubscriptionPeriod
    ) -> StoreKitProduct.SubscriptionPeriod {
        let unit: StoreKitProduct.SubscriptionPeriod.Unit =
            switch period.unit {
            case .day:
                .day
            case .week:
                .week
            case .month:
                .month
            case .year:
                .year
            @unknown default:
                .unknown
            }
        return StoreKitProduct.SubscriptionPeriod(unit: unit, value: period.value)
    }

    private static func productType(from type: Product.ProductType) -> StoreKitProductType {
        switch type {
        case .consumable:
            .consumable
        case .nonConsumable:
            .nonConsumable
        case .autoRenewable:
            .autoRenewable
        case .nonRenewable:
            .nonRenewable
        default:
            .unknown
        }
    }

    static func extractAppRevocationDate(from jsonRepresentation: Data) -> Date? {
        guard
            let object = try? JSONSerialization.jsonObject(with: jsonRepresentation) as? [String: Any],
            let rawMilliseconds = object["appRevocationDate"] as? NSNumber
        else {
            return nil
        }
        let milliseconds = rawMilliseconds.doubleValue
        guard milliseconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000.0)
    }
}
#endif
