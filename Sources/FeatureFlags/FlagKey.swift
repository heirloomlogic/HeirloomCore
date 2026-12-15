//
//  FlagKey.swift
//  FeatureFlags
//

import Foundation

/// Typed key for a boolean feature flag.
public struct BoolFlag: Sendable, Hashable {
    /// Wire-format key matching a `boolean` entry in the JSON config.
    public let key: String
    /// Returned when the flag is missing from remote config and has no local override.
    public let defaultValue: Bool

    /// Creates a typed boolean-flag key with an optional fail-safe default (`false`).
    public init(_ key: String, default defaultValue: Bool = false) {
        self.key = key
        self.defaultValue = defaultValue
    }
}

/// Typed key for a variant (A/B) flag.
public struct VariantFlag<Variant>: Sendable
where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
    /// Wire-format key matching a `variant` entry in the JSON config.
    public let key: String
    /// Returned when the flag is missing or the JSON variant doesn't match the enum.
    public let defaultValue: Variant

    /// Creates a typed variant-flag key with a fail-safe default.
    public init(_ key: String, default defaultValue: Variant) {
        self.key = key
        self.defaultValue = defaultValue
    }
}

extension VariantFlag: Equatable where Variant: Equatable {}
extension VariantFlag: Hashable where Variant: Hashable {}

/// Typed key for a remote-tunable scalar value flag.
public struct ValueFlag<Value: FlagScalar>: Sendable, Equatable, Hashable {
    /// Wire-format key matching a `value` entry in the JSON config.
    public let key: String
    /// Returned when the flag is missing or its type doesn't match `Value`.
    public let defaultValue: Value

    /// Creates a typed value-flag key with a fail-safe default.
    public init(_ key: String, default defaultValue: Value) {
        self.key = key
        self.defaultValue = defaultValue
    }
}
