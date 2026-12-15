//
//  RedeemCodeURL.swift
//  PaywallCore
//
//  Cross-platform Apple offer-code redemption outcomes, errors, and URL builder.
//

public import Foundation
internal import HeirloomSupport

/// Structured result of an offer-code redemption flow.
///
/// Completion timing differs by presentation path:
/// - **Native in-app sheet** (iOS, iPadOS, Mac Catalyst, macOS 15+, visionOS when
///   no pre-filled `code` is supplied): `.redeemed(productID:)` and `.failed(_:)`
///   are delivered after the post-redemption entitlement refresh completes (or
///   finishes cancelling). `.cancelled` is delivered immediately without
///   triggering an entitlement refresh.
/// - **External URL handoff** (pre-filled `code` or explicit URL fallback):
///   `.openedExternalURL(_:)` and `.failed(_:)` are delivered as soon as the URL
///   opener reports whether the handoff succeeded. When `.openedExternalURL(_:)`
///   is reported, ``PaywallController/isAwaitingExternalRedemption`` is armed so
///   entitlements refresh automatically when the app returns to the foreground.
public enum RedeemCodeOutcome: Sendable {
    /// The native in-app offer-code sheet completed and entitlement refresh has
    /// settled. `productID` is populated on OS 27+ when StoreKit returns a
    /// verified transaction, and `nil` on earlier OS versions.
    case redeemed(productID: String?)
    /// The App Store offer-code redemption URL was handed off externally.
    /// Entitlement refresh is armed via
    /// ``PaywallController/isAwaitingExternalRedemption`` and runs when the app
    /// returns to the foreground.
    case openedExternalURL(URL)
    /// The user dismissed or cancelled the redemption flow without completing it.
    /// No entitlement refresh was triggered.
    case cancelled
    /// The redemption flow, transaction verification, or external URL handoff
    /// failed with an error.
    case failed(any Error)
}

/// Errors raised when presenting or launching an offer-code redemption flow.
public enum RedeemCodeError: Error, LocalizedError, Sendable, Equatable {
    /// In-app and App Store offer-code redemption flows are unavailable on this
    /// platform (for example tvOS or watchOS).
    case unsupportedPlatform
    /// The platform URL handler declined to open the App Store redemption URL.
    case unableToOpenRedemptionURL(URL)

    /// Human-readable description of the redemption failure.
    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            "Offer code redemption is not supported on this platform."
        case .unableToOpenRedemptionURL(let url):
            "Unable to open the App Store redemption page (\(url.absoluteString))."
        }
    }
}

/// Builds App Store offer-code redemption URLs for pre-filled offer codes and
/// explicit external App Store handoff.
public enum RedeemCodeURL {
    /// Base Apple offer-code redemption page (`https://apps.apple.com/redeem`).
    public static let baseURL = URL(static: "https://apps.apple.com/redeem")

    /// Constructs an App Store redemption URL with optional Apple App ID and
    /// pre-filled offer code query parameters.
    ///
    /// When `appID` is non-empty, `ctx=offercodes` and `id=<appID>` are included
    /// so the App Store routes custom offer codes to the target app.
    ///
    /// - Parameters:
    ///   - appID: Numeric App Store Connect Apple ID for the target app.
    ///   - code: Optional offer code to pre-fill in the redemption prompt.
    /// - Returns: A properly percent-encoded App Store redemption `URL`.
    public static func url(appID: String? = nil, code: String? = nil) -> URL {
        let normalizedAppID = normalizedComponent(appID)
        let normalizedCode = normalizedComponent(code)

        var queryItems: [URLQueryItem] = []
        if let normalizedAppID {
            queryItems.append(URLQueryItem(name: "ctx", value: "offercodes"))
            queryItems.append(URLQueryItem(name: "id", value: normalizedAppID))
        }
        if let normalizedCode {
            queryItems.append(URLQueryItem(name: "code", value: normalizedCode))
        }
        guard !queryItems.isEmpty,
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else {
            return baseURL
        }
        components.queryItems = queryItems
        return components.url ?? baseURL
    }

    package static func normalizedComponent(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
