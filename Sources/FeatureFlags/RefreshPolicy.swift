//
//  RefreshPolicy.swift
//  FeatureFlags
//

import Foundation

/// Controls how automatic refreshes are debounced.
public enum RefreshPolicy: Sendable, Equatable, Hashable {
    /// Every refresh triggers a fetch. No debouncing.
    case manual
    /// Debounce refreshes while both wall-clock (`0 <= now() - lastFetchedAt < minInterval`)
    /// and in-memory monotonic (`ContinuousClock`) elapsed time stay within `minInterval`.
    case automatic(minInterval: Duration)

    /// Default automatic policy: 5-minute debounce.
    public static let automatic: RefreshPolicy = .automatic(minInterval: .seconds(300))
}
