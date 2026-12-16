//
//  EntitlementMirror.swift
//  PaywallCore
//

public import Foundation

/// Minimal, `Codable` entitlement projection for App Group handoff to WidgetKit,
/// Watch, and other extensions that avoid linking StoreKit.
///
/// Extensions can either link `PaywallCore` and decode `EntitlementMirror`
/// directly, or decode the same two-field JSON schema (`isUnlocked: Bool`,
/// `trialEndsAt: Date?`) into a local `Codable` struct without importing
/// `PaywallCore`.
public struct EntitlementMirror: Codable, Sendable, Equatable, Hashable {
    /// `true` when the user holds a paid entitlement that does not depend on a
    /// free trial expiration date.
    public let isUnlocked: Bool

    /// Expiration deadline of an unpaid trial, or `nil` when unlocked or when
    /// no trial deadline is recorded.
    public let trialEndsAt: Date?

    /// Creates a mirror payload with an explicit unlock flag and optional trial
    /// expiration deadline.
    ///
    /// - Parameters:
    ///   - isUnlocked: `true` for a paid entitlement; `false` otherwise.
    ///   - trialEndsAt: Trial expiration deadline for unpaid access checks, or
    ///     `nil`.
    public init(isUnlocked: Bool, trialEndsAt: Date? = nil) {
        self.isUnlocked = isUnlocked
        self.trialEndsAt = trialEndsAt
    }

    /// Creates a mirror payload projected from `snapshot`.
    ///
    /// Paid snapshots (`snapshot.isPaid == true`) set `isUnlocked = true` and
    /// clear `trialEndsAt` to `nil`. Unpaid snapshots set `isUnlocked = false`
    /// and carry `snapshot.trial.expiresAt`.
    ///
    /// - Parameter snapshot: Entitlement snapshot to project.
    public init(snapshot: EntitlementSnapshot) {
        let isPaid = snapshot.isPaid
        self.init(
            isUnlocked: isPaid,
            trialEndsAt: isPaid ? nil : snapshot.trial.expiresAt
        )
    }

    /// Returns `true` when the mirror grants access at `date`.
    ///
    /// Unlocked mirrors always return `true`. Otherwise access is granted only
    /// while `date` is strictly before `trialEndsAt`.
    ///
    /// - Parameter date: Reference timestamp to evaluate access against.
    /// - Returns: `true` when access is granted at `date`; otherwise `false`.
    public func hasAccess(at date: Date) -> Bool {
        if isUnlocked { return true }
        guard let trialEndsAt else { return false }
        return date < trialEndsAt
    }

    /// Returns the next date after `date` when access steps down from granted
    /// to revoked, or `nil` when no future transition is scheduled.
    ///
    /// Returns `trialEndsAt` when `!isUnlocked`, `trialEndsAt != nil`, and
    /// `date < trialEndsAt`. WidgetKit providers can schedule a timeline entry
    /// at the returned date so widgets update at trial expiration without
    /// reopening the main app.
    ///
    /// - Parameter date: Reference timestamp for scheduling the next transition.
    /// - Returns: `trialEndsAt` if a future expiration transition exists;
    ///   otherwise `nil`.
    public func nextTransitionDate(after date: Date) -> Date? {
        guard !isUnlocked, let trialEndsAt, date < trialEndsAt else { return nil }
        return trialEndsAt
    }
}
