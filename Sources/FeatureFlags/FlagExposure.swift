//
//  FlagExposure.swift
//  FeatureFlags
//

/// Event payload emitted when a user is shown a feature flag's evaluated value.
public struct FlagExposure: Sendable, Equatable, Hashable, CustomStringConvertible {
    /// Wire-format key of the exposed flag.
    public let key: String
    /// Evaluated flag value rendered to the user.
    public let value: FlagValue
    /// Bucketing identity used to evaluate the exposed flag.
    public let bucketingID: String

    /// Creates an exposure event record.
    public init(key: String, value: FlagValue, bucketingID: String) {
        self.key = key
        self.value = value
        self.bucketingID = bucketingID
    }

    /// Summary suitable for diagnostics, redacting `bucketingID`.
    public var description: String {
        "FlagExposure(key: \(key), value: \(value), bucketingID: <redacted>)"
    }
}
