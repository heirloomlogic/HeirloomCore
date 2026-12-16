//
//  RedeemCodeCancellation.swift
//  StoreKitPaywall
//
//  Pure StoreKit offer-code cancellation classification and OS 27+ transaction
//  finishing policy.
//

#if canImport(StoreKit)
import Foundation
internal import PaywallCore
import StoreKit
import os

private let redeemCodeLogger = Logger(subsystem: "com.heirloomlogic.core", category: "StoreKitPaywall")

/// Classifies StoreKit and Foundation errors that represent user-initiated
/// cancellation of an offer-code redemption flow.
public enum RedeemCodeCancellation {
    private static let maxRecursionDepth = 16

    /// Returns `true` when `error` (or a wrapped underlying error) represents a
    /// user cancellation rather than a redemption failure.
    ///
    /// Recursively detects:
    /// - `CancellationError`
    /// - `StoreKitError.userCancelled`
    /// - `StoreKitError.systemError(_:)`
    /// - `NSError` with `SKErrorDomain` and `SKError.paymentCancelled`
    /// - `NSError` with `NSCocoaErrorDomain` and `NSUserCancelledError`
    /// - `NSUnderlyingErrorKey` and `NSMultipleUnderlyingErrorsKey` chains
    ///
    /// - Parameter error: Error surfaced by StoreKit offer-code redemption.
    /// - Returns: `true` if `error` represents user cancellation.
    public static func isCancellation(_ error: any Error) -> Bool {
        isCancellation(error, remainingDepth: maxRecursionDepth)
    }

    private static func isCancellation(_ error: any Error, remainingDepth: Int) -> Bool {
        guard remainingDepth > 0 else { return false }
        if error is CancellationError {
            return true
        }
        if let storeKitError = error as? StoreKitError {
            switch storeKitError {
            case .userCancelled:
                return true
            case .systemError(let underlying):
                return isCancellation(underlying, remainingDepth: remainingDepth - 1)
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == SKErrorDomain && nsError.code == SKError.paymentCancelled.rawValue {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error,
            isCancellation(underlying, remainingDepth: remainingDepth - 1)
        {
            return true
        }
        if let underlyingErrors = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [any Error] {
            for underlying in underlyingErrors
            where isCancellation(underlying, remainingDepth: remainingDepth - 1) {
                return true
            }
        }
        return false
    }
}

/// Resolves whether a verified OS 27+ offer-code transaction for `productID`
/// should be finished by `StoreKitPaywall`.
@MainActor
struct RedemptionTransactionPolicy {
    let shouldFinishTransaction: (@MainActor (String) -> Bool)?
    let productIDs: Set<String>?
    let environmentService: StoreKitPaywallService?
    let controller: PaywallController

    func shouldFinish(productID: String) -> Bool {
        if let shouldFinishTransaction {
            return shouldFinishTransaction(productID)
        }
        if let productIDs {
            return productIDs.contains(productID)
        }
        if let environmentService {
            return environmentService.configuration.allProductIDs.contains(productID)
        }
        if let configuredIDs = controller.configuredProductIDs {
            return configuredIDs.contains(productID)
        }
        redeemCodeLogger.debug(
            "Skipping transaction.finish() for '\(productID, privacy: .public)' because no allowed productIDs or StoreKitPaywallService were configured."
        )
        return false
    }
}
#endif
