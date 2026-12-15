//
//  RedeemCodeURL.swift
//  PaywallCore
//
//  Cross-platform Apple offer-code redemption URL builder and errors.
//

public import Foundation
internal import HeirloomSupport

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

/// Builds App Store offer-code redemption URLs for platforms without an in-app
/// StoreKit redemption sheet (such as macOS).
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

    private static func normalizedComponent(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
