//
//  FeatureFlagsService.swift
//  FeatureFlags
//

public import Foundation
internal import HeirloomSupport
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif

/// Provider-agnostic feature-flags backend.
public protocol FeatureFlagsService: Sendable {
    /// Fetches the latest wire-format feature-flags config.
    func fetch() async throws -> FeatureFlagsConfig

    /// Cache isolation scope for persisting and hydrating configs across
    /// launches, or `nil` when unscoped.
    var cacheScope: String? { get }
}

extension FeatureFlagsService {
    /// Default unscoped cache key (`nil`).
    public var cacheScope: String? { nil }
}

/// Static feature-flags service returning a fixed config.
public struct StaticFeatureFlagsService: FeatureFlagsService, Equatable, Hashable {
    /// Fixed config returned by ``fetch()``.
    public let config: FeatureFlagsConfig

    /// Creates a service that always returns `config`.
    public init(config: FeatureFlagsConfig = .empty) {
        self.config = config
    }

    /// Returns the configured static config immediately.
    public func fetch() async throws -> FeatureFlagsConfig {
        config
    }
}

/// Default service: fetches the JSON wire format from an HTTPS URL.
public struct HTTPFeatureFlagsService: FeatureFlagsService {
    private static let maxResponseBytes = 1_000_000

    /// URL of the JSON config endpoint.
    public let url: URL
    /// Endpoint digest isolating cached configs per endpoint URL.
    public let cacheScope: String?
    /// Maximum duration allowed for the complete HTTP fetch (headers and body).
    public let fetchTimeout: Duration
    private let session: URLSession
    private let decoder: JSONDecoder

    /// Creates a service that fetches the feature-flags JSON from `url`.
    public init(
        url: URL,
        fetchTimeout: Duration = .seconds(10),
        session: URLSession? = nil,
        decoder: JSONDecoder = .init()
    ) {
        precondition(
            Self.isAllowedEndpoint(url),
            "HTTPFeatureFlagsService URL must use HTTPS: \(FetchFailureLog.loggable(url))"
        )
        BoundedResponse.warnIfLoopbackInRelease(url, channel: "Feature flags")
        self.url = url
        self.cacheScope = Self.endpointDigest(for: url)
        self.fetchTimeout = fetchTimeout
        self.session = session ?? BoundedResponse.ephemeralSession
        self.decoder = decoder
    }

    static func isAllowedEndpoint(_ url: URL) -> Bool {
        BoundedResponse.isAllowedEndpoint(url)
    }

    static func endpointDigest(for endpoint: URL) -> String {
        PureSHA256.hexDigest(endpoint.absoluteString)
    }

    /// Fetches and decodes the wire-format config.
    public func fetch() async throws -> FeatureFlagsConfig {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let deadline = BoundedResponse.deadline(forTimeout: fetchTimeout.timeInterval)
        if let deadline {
            request.timeoutInterval = deadline.timeInterval
        }

        let data = try await BoundedResponse.data(
            for: request,
            session: session,
            limit: Self.maxResponseBytes,
            deadline: deadline
        )

        return try decoder.decode(FeatureFlagsConfig.self, from: data)
    }
}
