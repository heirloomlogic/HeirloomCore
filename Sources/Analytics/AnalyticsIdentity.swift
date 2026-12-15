//
//  AnalyticsIdentity.swift
//  Analytics
//

/// Snapshot of user identity and profile properties synchronized through
/// ``AnalyticsClient/syncIdentity(_:)``.
public struct AnalyticsIdentity: Equatable, Sendable {
    /// Active user identifier, or `nil` when signed out / anonymous.
    public var userID: String?
    /// Full set of people properties currently active for `userID`.
    public var userProperties: [String: AnalyticsValue]

    /// Creates an identity snapshot.
    public init(userID: String? = nil, userProperties: [String: AnalyticsValue] = [:]) {
        self.userID = userID
        self.userProperties = userProperties
    }

    /// Computes incremental people-property updates from `previous` to `next`,
    /// emitting ``AnalyticsValue/null`` for keys present in `previous` and
    /// omitted from `next`.
    public static func propertyDiff(
        from previous: [String: AnalyticsValue],
        to next: [String: AnalyticsValue]
    ) -> [String: AnalyticsValue] {
        var diff = next
        for key in previous.keys where next[key] == nil {
            diff[key] = .null
        }
        return diff
    }
}
