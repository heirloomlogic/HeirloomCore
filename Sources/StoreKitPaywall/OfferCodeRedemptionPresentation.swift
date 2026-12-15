//
//  OfferCodeRedemptionPresentation.swift
//  StoreKitPaywall
//
//  Imperative UIWindowScene offer-code redemption helper for PaywallController.
//

#if canImport(StoreKit) && canImport(UIKit) && (os(iOS) || os(visionOS))
public import PaywallCore
internal import StoreKit
public import UIKit

extension PaywallController {
    /// Presents StoreKit's native offer-code redemption sheet from `scene` and
    /// refreshes entitlements on `self` when the flow finishes.
    ///
    /// - Parameter scene: Active `UIWindowScene` hosting the redemption sheet.
    /// - Throws: Any error thrown by StoreKit's offer-code redemption sheet.
    @available(iOS 16.0, macCatalyst 16.0, visionOS 1.0, *)
    public func presentOfferCodeRedeemSheet(in scene: UIWindowScene) async throws {
        try await presentOfferCodeRedeemSheet(in: scene) { targetScene in
            try await AppStore.presentOfferCodeRedeemSheet(in: targetScene)
        }
    }

    func presentOfferCodeRedeemSheet(
        in scene: UIWindowScene,
        presenter: @MainActor (UIWindowScene) async throws -> Void
    ) async throws {
        try await performOfferCodeRedemption {
            try await presenter(scene)
        }
    }
}
#endif
