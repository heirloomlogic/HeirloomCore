//
//  PaywallService.swift
//  PaywallCore
//

/// Provider-agnostic paywall service protocol.
///
/// Conformers may throw ``EntitlementReadError/superseded`` (or
/// `CancellationError` / `URLError(.cancelled)`) from ``customerInfo()`` or
/// ``restorePurchases()`` when a request is superseded or cancelled.
public protocol PaywallService: Sendable {
    /// Reads the user's current entitlement snapshot.
    func customerInfo() async throws -> EntitlementSnapshot

    /// Long-lived stream of entitlement updates.
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot>

    /// Restores previously completed purchases.
    func restorePurchases() async throws -> EntitlementSnapshot

    /// Clears any cached entitlement state held by the service (for example on
    /// sign-out or reset). Defaults to a no-op returning `true`.
    @discardableResult
    func clearCache() -> Bool
}

extension PaywallService {
    /// Clears any cached entitlement state held by the service. Defaults to a
    /// no-op returning `true`.
    @discardableResult
    public func clearCache() -> Bool { true }
}

package protocol RedeemableProductIDProvider: Sendable {
    var configuredProductIDs: Set<String>? { get }
}

package struct EntitlementCacheFence: Hashable, Sendable {
    let epoch: UInt64
}

package protocol EntitlementCacheRecording: Sendable {
    func captureCacheFence() -> EntitlementCacheFence

    func isCacheFenceCurrent(_ fence: EntitlementCacheFence) -> Bool

    @discardableResult
    func recordEntitlement(
        _ snapshot: EntitlementSnapshot,
        fence: EntitlementCacheFence
    ) -> Bool
}

/// Test/preview service that returns configurable entitlement snapshots.
public struct MockPaywallService: PaywallService, Equatable, Hashable {
    private let snapshot: EntitlementSnapshot

    /// Creates a mock service returning the given entitlement status.
    public init(
        isPro: Bool = false,
        hasPermanentLicense: Bool = false,
        isInBillingGracePeriod: Bool = false,
        trial: TrialStatus = .none
    ) {
        self.snapshot = EntitlementSnapshot(
            isPro: isPro || isInBillingGracePeriod,
            hasPermanentLicense: hasPermanentLicense,
            isInBillingGracePeriod: isInBillingGracePeriod,
            trial: trial
        )
    }

    /// Fetches the current entitlement status.
    public func customerInfo() async throws -> EntitlementSnapshot { snapshot }

    /// Long-lived stream of entitlement status updates. Yields `snapshot`
    /// once before finishing.
    public func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        let snapshot = self.snapshot
        return AsyncStream { continuation in
            continuation.yield(snapshot)
            continuation.finish()
        }
    }

    /// Restores previously completed purchases.
    public func restorePurchases() async throws -> EntitlementSnapshot { snapshot }
}
