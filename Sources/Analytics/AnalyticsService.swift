//
//  AnalyticsService.swift
//  Analytics
//

/// Provider-agnostic analytics backend.
///
/// Implementations handle their own batching, retry, network failure,
/// and offline queueing. ``AnalyticsClient`` serializes calls in dispatch
/// order, capping queued `track` calls and `identify`/`alias` calls at 1,000
/// each while never dropping `reset`.
public protocol AnalyticsService: Sendable {
    /// Record an event.
    func track(_ event: AnalyticsEvent) async

    /// Identify the active user with optional people properties.
    ///
    /// Implementations storing a user profile must set each property in
    /// `properties`, leave omitted keys untouched, and delete keys whose value
    /// is ``AnalyticsValue/null``.
    func identify(userID: String, properties: [String: AnalyticsValue]) async

    /// Link an anonymous distinct ID to a known user ID.
    func alias(newID: String, previousID: String?) async

    /// Clear local identity (logout). Subsequent events should be anonymous.
    func reset() async

    /// Drain any in-flight buffers.
    func flush() async
}

/// No-op service. Use as a default during development or in previews where
/// no real analytics backend is configured.
public struct NoOpAnalyticsService: AnalyticsService, Equatable, Hashable {
    /// Creates a no-op analytics service.
    public init() {}

    /// No-op.
    public func track(_ event: AnalyticsEvent) async {}
    /// No-op.
    public func identify(userID: String, properties: [String: AnalyticsValue]) async {}
    /// No-op.
    public func alias(newID: String, previousID: String?) async {}
    /// No-op.
    public func reset() async {}
    /// No-op.
    public func flush() async {}
}

extension AnalyticsService where Self == NoOpAnalyticsService {
    /// Silent no-op analytics service for previews and development wiring.
    public static var noOp: NoOpAnalyticsService { NoOpAnalyticsService() }
}
