//
//  FlagValue.swift
//  FeatureFlags
//

import Foundation

/// A scalar Swift type supported by ``ValueFlag`` and ``FlagValue``.
///
/// Conforming types shipped by `FeatureFlags` are `Bool`, `Int`, `Double`, and `String`.
public protocol FlagScalar: Sendable, Hashable {
    /// Converts this scalar value into its ``FlagValue`` wire representation.
    var flagValue: FlagValue { get }

    /// Extracts a scalar of this type from a ``FlagValue``, returning `nil`
    /// if the representation is incompatible.
    init?(flagValue: FlagValue)
}

extension Bool: FlagScalar {
    /// Wire representation of this boolean scalar.
    public var flagValue: FlagValue { .bool(self) }

    /// Extracts a `Bool` from ``FlagValue/bool(_:)``.
    public init?(flagValue: FlagValue) {
        guard case .bool(let value) = flagValue else { return nil }
        self = value
    }
}

extension Int: FlagScalar {
    /// Wire representation of this integer scalar.
    public var flagValue: FlagValue { .int(self) }

    /// Extracts an `Int` from ``FlagValue/int(_:)``.
    public init?(flagValue: FlagValue) {
        guard case .int(let value) = flagValue else { return nil }
        self = value
    }
}

extension Double: FlagScalar {
    /// Wire representation of this floating-point scalar.
    public var flagValue: FlagValue { .double(self) }

    /// Extracts a `Double` from ``FlagValue/double(_:)`` or coerces a
    /// whole-number ``FlagValue/int(_:)``.
    public init?(flagValue: FlagValue) {
        switch flagValue {
        case .double(let value):
            guard value.isFinite else { return nil }
            self = value
        case .int(let value):
            self = Double(value)
        case .bool, .string:
            return nil
        }
    }
}

extension String: FlagScalar {
    /// Wire representation of this string scalar.
    public var flagValue: FlagValue { .string(self) }

    /// Extracts a `String` from ``FlagValue/string(_:)``.
    public init?(flagValue: FlagValue) {
        guard case .string(let value) = flagValue else { return nil }
        self = value
    }
}

/// A typed value for a feature flag — boolean, integer, double, or string.
public enum FlagValue: Sendable, Hashable, Codable {
    /// Boolean flag value.
    case bool(Bool)
    /// Integer flag value.
    case int(Int)
    /// Finite double flag value.
    case double(Double)
    /// String flag value.
    case string(String)

    /// Treats two `.double(NaN)` values as equal while comparing all other cases structurally.
    public static func == (lhs: FlagValue, rhs: FlagValue) -> Bool {
        switch (lhs, rhs) {
        case (.bool(let a), .bool(let b)):
            a == b
        case (.int(let a), .int(let b)):
            a == b
        case (.double(let a), .double(let b)):
            (a.isNaN && b.isNaN) || a == b
        case (.string(let a), .string(let b)):
            a == b
        default:
            false
        }
    }

    /// Hashes values consistently with ``==(_:_:)``, canonicalizing `NaN` and `-0.0`.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .bool(let value):
            hasher.combine(0)
            hasher.combine(value)
        case .int(let value):
            hasher.combine(1)
            hasher.combine(value)
        case .double(let value):
            hasher.combine(2)
            if value.isNaN {
                hasher.combine(UInt8(1))
                hasher.combine(Double.nan.bitPattern)
            } else {
                let normalized = value == 0 ? 0.0 : value
                hasher.combine(UInt8(0))
                hasher.combine(normalized.bitPattern)
            }
        case .string(let value):
            hasher.combine(3)
            hasher.combine(value)
        }
    }

    /// Decodes a single JSON scalar — `Bool`, `Int`, `Double`, or `String`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let v = try? container.decode(Bool.self) {
            self = .bool(v)
            return
        }
        if let v = try? container.decode(Int.self) {
            self = .int(v)
            return
        }
        if let v = try? container.decode(Double.self) {
            guard v.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "FlagValue double must be finite"
                )
            }
            self = .double(v)
            return
        }
        if let v = try? container.decode(String.self) {
            self = .string(v)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "FlagValue must be Bool, Int, Double, or String"
        )
    }

    /// Encodes the underlying scalar as a single JSON value.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v):
            guard v.isFinite else {
                throw EncodingError.invalidValue(
                    v,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "FlagValue double must be finite"
                    )
                )
            }
            try container.encode(v)
        case .string(let v): try container.encode(v)
        }
    }

    var isFinite: Bool {
        if case .double(let value) = self { return value.isFinite }
        return true
    }

    /// Extracts a supported scalar flag value, coercing whole-number `.int`
    /// values to `Double` when reading as `Double`.
    public func scalar<Value: FlagScalar>(as type: Value.Type = Value.self) -> Value? {
        Value(flagValue: self)
    }

    /// Underlying `Bool` if this value is `.bool`, otherwise `nil`.
    public var boolValue: Bool? { scalar() }
    /// Underlying `Int` if this value is `.int`, otherwise `nil`.
    public var intValue: Int? { scalar() }
    /// Underlying `Double` if this value is `.double` or `.int` (finite), otherwise `nil`.
    public var doubleValue: Double? { scalar() }
    /// Underlying `String` if this value is `.string`, otherwise `nil`.
    public var stringValue: String? { scalar() }
}

extension FlagValue:
    ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral,
    ExpressibleByStringLiteral
{
    /// Creates a `.bool` flag value from a boolean literal.
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    /// Creates an `.int` flag value from an integer literal.
    public init(integerLiteral value: Int) { self = .int(value) }
    /// Creates a `.double` flag value from a floating-point literal.
    public init(floatLiteral value: Double) { self = .double(value) }
    /// Creates a `.string` flag value from a string literal.
    public init(stringLiteral value: String) { self = .string(value) }
}
