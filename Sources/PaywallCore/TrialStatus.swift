//
//  TrialStatus.swift
//  PaywallCore
//

public import Foundation

/// Lifecycle state of a user's free trial, exposed on ``EntitlementSnapshot``
/// for downstream UI messaging and gating.
public enum TrialStatus: Sendable, Equatable, Hashable, Codable {
    /// No trial is active or recorded.
    case none
    /// The user is currently inside an active free-trial window.
    case active(startedAt: Date, expiresAt: Date)
    /// The user's free trial has ended without a paid unlock.
    case expired(endedAt: Date)

    /// `true` while the trial is ``active(startedAt:expiresAt:)``.
    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    /// `true` when the trial is ``active(startedAt:expiresAt:)`` and `now` is
    /// strictly before its expiration deadline.
    public func isActive(at now: Date) -> Bool {
        guard case .active(_, let expiresAt) = self else { return false }
        return now < expiresAt
    }

    /// `true` when the trial is ``expired(endedAt:)``.
    public var isExpired: Bool {
        if case .expired = self { return true }
        return false
    }

    /// When an active trial began, or `nil` when not active.
    public var startedAt: Date? {
        if case .active(let startedAt, _) = self { return startedAt }
        return nil
    }

    /// When the trial expires (if active) or ended (if expired), or `nil` for
    /// ``none``.
    public var expiresAt: Date? {
        switch self {
        case .none:
            nil
        case .active(_, let expiresAt):
            expiresAt
        case .expired(let endedAt):
            endedAt
        }
    }

    /// Duration remaining until an active trial expires, clamped to a
    /// non-negative finite duration (`.zero` minimum), or `nil` when the trial
    /// is not active.
    public func timeRemaining(from now: Date) -> Duration? {
        guard case .active(_, let expiresAt) = self else { return nil }
        let interval = expiresAt.timeIntervalSince(now)
        guard interval.isFinite, interval > 0 else { return .zero }
        let clamped = min(interval, Double(Int64.max / 2))
        return .seconds(clamped)
    }

    /// Whole days remaining in an active trial, rounded up so a partial final
    /// day still reads as `1`, or `nil` when not active.
    public func daysRemaining(from now: Date) -> Int? {
        guard case .active(_, let expiresAt) = self else { return nil }
        let remaining = expiresAt.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return 0 }
        let days = ceil(remaining / 86_400)
        guard days.isFinite, days < Double(Int.max) else { return Int.max }
        return Int(days)
    }
}
