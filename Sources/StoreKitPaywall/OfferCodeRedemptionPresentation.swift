//
//  OfferCodeRedemptionPresentation.swift
//  StoreKitPaywall
//
//  Imperative UIKit and AppKit offer-code redemption helpers for PaywallController.
//

#if canImport(StoreKit) && ((canImport(UIKit) && (os(iOS) || os(visionOS))) || (canImport(AppKit) && os(macOS)))
public import PaywallCore
public import StoreKit

#if canImport(AppKit) && os(macOS)
public import AppKit
#elseif canImport(UIKit) && (os(iOS) || os(visionOS))
public import UIKit
#endif

enum ImperativeVerificationOutcome: Sendable {
    case verified(productID: String, finish: @Sendable () async -> Void)
    case unverified(any Error)

    init(_ result: VerificationResult<Transaction>) {
        switch result {
        case .verified(let transaction):
            self = .verified(productID: transaction.productID, finish: { await transaction.finish() })
        case .unverified(_, let error):
            self = .unverified(error)
        }
    }
}

extension PaywallController {
    fileprivate func performLegacyImperativeRedemption(
        _ present: @MainActor () async throws -> Void
    ) async -> RedeemCodeOutcome {
        await performOfferCodeRedemption(isCancellation: RedeemCodeCancellation.isCancellation) {
            try await present()
            return .redeemed(productID: nil, finish: nil)
        }
    }

    fileprivate func performVerifiedImperativeRedemption(
        productIDs: Set<String>?,
        shouldFinishTransaction: (@MainActor (String) -> Bool)?,
        _ present: @MainActor () async throws -> ImperativeVerificationOutcome
    ) async -> RedeemCodeOutcome {
        let policy = RedemptionTransactionPolicy(
            shouldFinishTransaction: shouldFinishTransaction,
            productIDs: productIDs,
            environmentService: nil,
            controller: self
        )
        return await performOfferCodeRedemption(isCancellation: RedeemCodeCancellation.isCancellation) {
            switch try await present() {
            case .verified(let productID, let finish):
                let finishIfAllowed: (@Sendable () async -> Void)? =
                    policy.shouldFinish(productID: productID) ? finish : nil
                return .redeemed(productID: productID, finish: finishIfAllowed)
            case .unverified(let error):
                return .failed(error)
            }
        }
    }
}

#if canImport(UIKit) && (os(iOS) || os(visionOS))
extension PaywallController {
    /// Presents StoreKit's native offer-code redemption sheet from `scene`,
    /// updates ``PaywallCore/PaywallController/isRedeemingCode``, and refreshes
    /// entitlements on `self` when the flow completes or fails (skipping refresh
    /// on user cancellation).
    ///
    /// - Parameter scene: Active `UIWindowScene` hosting the redemption sheet.
    /// - Returns: Structured ``RedeemCodeOutcome`` classifying redemption,
    ///   cancellation, or failure.
    @available(iOS 16.0, macCatalyst 16.0, visionOS 1.0, *)
    @discardableResult
    public func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async -> RedeemCodeOutcome {
        await presentOfferCodeRedeemSheet(in: scene) { targetScene in
            try await AppStore.presentOfferCodeRedeemSheet(in: targetScene)
        }
    }

    func presentOfferCodeRedeemSheet(
        in scene: UIWindowScene,
        presenter: @MainActor (UIWindowScene) async throws -> Void
    ) async -> RedeemCodeOutcome {
        await performLegacyImperativeRedemption {
            try await presenter(scene)
        }
    }

    #if compiler(>=6.4)
    /// Presents StoreKit's native offer-code redemption sheet from
    /// `viewController` on OS 27+, checks verified transaction ownership before
    /// calling `finish()`, updates ``PaywallCore/PaywallController/isRedeemingCode``,
    /// and refreshes entitlements on `self` unless cancelled.
    ///
    /// - Parameters:
    ///   - viewController: Presenting `UIViewController`.
    ///   - options: StoreKit redemption options (defaults to `[]`).
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     transactions may be finished automatically. Defaults to `self`'s
    ///     underlying ``StoreKitPaywallService`` configuration when present.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup.
    /// - Returns: Structured ``RedeemCodeOutcome`` including `productID` when
    ///   a verified transaction is returned.
    @available(iOS 27.0, macCatalyst 27.0, visionOS 27.0, *)
    @discardableResult
    public func presentOfferCodeRedeemSheet(
        from viewController: UIViewController,
        options: Set<StoreKit.RedeemOption> = [],
        productIDs: Set<String>? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil
    ) async -> RedeemCodeOutcome {
        await presentOfferCodeRedeemSheet(
            from: viewController,
            options: options,
            productIDs: productIDs,
            shouldFinishTransaction: shouldFinishTransaction
        ) { targetController, redeemOptions in
            let verification = try await AppStore.presentOfferCodeRedeemSheet(
                from: targetController,
                options: redeemOptions
            )
            return ImperativeVerificationOutcome(verification)
        }
    }

    @available(iOS 27.0, macCatalyst 27.0, visionOS 27.0, *)
    func presentOfferCodeRedeemSheet(
        from viewController: UIViewController,
        options: Set<StoreKit.RedeemOption> = [],
        productIDs: Set<String>? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil,
        presenter:
            @MainActor (UIViewController, Set<StoreKit.RedeemOption>) async throws -> ImperativeVerificationOutcome
    ) async -> RedeemCodeOutcome {
        await performVerifiedImperativeRedemption(
            productIDs: productIDs,
            shouldFinishTransaction: shouldFinishTransaction
        ) {
            try await presenter(viewController, options)
        }
    }
    #endif
}
#endif

#if canImport(AppKit) && os(macOS)
extension PaywallController {
    /// Presents StoreKit's native offer-code redemption sheet from
    /// `viewController` on macOS 15+, updates
    /// ``PaywallCore/PaywallController/isRedeemingCode``, and refreshes
    /// entitlements on `self` unless cancelled.
    ///
    /// - Parameter viewController: Presenting `NSViewController`.
    /// - Returns: Structured ``RedeemCodeOutcome`` classifying redemption,
    ///   cancellation, or failure.
    @available(macOS 15.0, *)
    @discardableResult
    public func presentOfferCodeRedeemSheet(
        from viewController: NSViewController
    ) async -> RedeemCodeOutcome {
        await presentOfferCodeRedeemSheet(from: viewController) { targetController in
            try await AppStore.presentOfferCodeRedeemSheet(from: targetController)
        }
    }

    func presentOfferCodeRedeemSheet(
        from viewController: NSViewController,
        presenter: @MainActor (NSViewController) async throws -> Void
    ) async -> RedeemCodeOutcome {
        await performLegacyImperativeRedemption {
            try await presenter(viewController)
        }
    }

    #if compiler(>=6.4)
    /// Presents StoreKit's native offer-code redemption sheet from `window` on
    /// macOS 27+, checks verified transaction ownership before calling `finish()`,
    /// updates ``PaywallCore/PaywallController/isRedeemingCode``, and refreshes
    /// entitlements on `self` unless cancelled.
    ///
    /// - Parameters:
    ///   - window: Presenting `NSWindow`.
    ///   - options: StoreKit redemption options (defaults to `[]`).
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     transactions may be finished automatically. Defaults to `self`'s
    ///     underlying ``StoreKitPaywallService`` configuration when present.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup.
    /// - Returns: Structured ``RedeemCodeOutcome`` including `productID` when
    ///   a verified transaction is returned.
    @available(macOS 27.0, *)
    @discardableResult
    public func presentOfferCodeRedeemSheet(
        from window: NSWindow,
        options: Set<StoreKit.RedeemOption> = [],
        productIDs: Set<String>? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil
    ) async -> RedeemCodeOutcome {
        await presentOfferCodeRedeemSheet(
            from: window,
            options: options,
            productIDs: productIDs,
            shouldFinishTransaction: shouldFinishTransaction
        ) { targetWindow, redeemOptions in
            let verification = try await AppStore.presentOfferCodeRedeemSheet(
                from: targetWindow,
                options: redeemOptions
            )
            return ImperativeVerificationOutcome(verification)
        }
    }

    @available(macOS 27.0, *)
    func presentOfferCodeRedeemSheet(
        from window: NSWindow,
        options: Set<StoreKit.RedeemOption> = [],
        productIDs: Set<String>? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil,
        presenter:
            @MainActor (NSWindow, Set<StoreKit.RedeemOption>) async throws -> ImperativeVerificationOutcome
    ) async -> RedeemCodeOutcome {
        await performVerifiedImperativeRedemption(
            productIDs: productIDs,
            shouldFinishTransaction: shouldFinishTransaction
        ) {
            try await presenter(window, options)
        }
    }
    #endif
}
#endif
#endif
