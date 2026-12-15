//
//  FeatureFlagsConfig.swift
//  FeatureFlags
//

import Foundation
internal import HeirloomSupport

private let featureFlagsConfigLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "featureflags")

/// Wire-format root for a feature-flags JSON config.
public struct FeatureFlagsConfig: Sendable, Equatable, Hashable, Codable {
    static let maxFlagCount = 2_048

    /// Schema version. Currently `1`.
    public let version: Int

    /// Flag definitions keyed by stable string key.
    public let flags: [String: FlagDefinition]

    /// An empty config — no flags.
    public static let empty = FeatureFlagsConfig(version: 1, flags: [:])

    /// Creates a config with the given version and flag definitions.
    public init(version: Int = 1, flags: [String: FlagDefinition]) {
        self.version = version
        self.flags = flags
    }

    /// Decodes a wire-format config. Throws if `version` is not `1`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: "unsupported feature-flags config version \(version)"
            )
        }
        self.version = version
        let flagsContainer = try container.nestedContainer(
            keyedBy: DynamicCodingKey.self,
            forKey: .flags
        )
        let keys = flagsContainer.allKeys
        guard keys.count <= Self.maxFlagCount else {
            throw DecodingError.dataCorruptedError(
                forKey: .flags,
                in: container,
                debugDescription: "feature-flags config exceeds \(Self.maxFlagCount) flags"
            )
        }
        var decodedFlags: [String: FlagDefinition] = [:]
        decodedFlags.reserveCapacity(keys.count)
        var unknownEntries: [(key: String, type: String)] = []
        for key in keys {
            let entry = try flagsContainer.decode(Entry.self, forKey: key)
            if let definition = entry.definition {
                decodedFlags[key.stringValue] = definition
            } else {
                unknownEntries.append((key: key.stringValue, type: entry.type))
            }
        }
        if !unknownEntries.isEmpty {
            unknownEntries.sort { $0.key < $1.key }
            for entry in unknownEntries.prefix(5) {
                let safeKey = Self.sanitizeDiagnostic(entry.key)
                let safeType = Self.sanitizeDiagnostic(entry.type)
                featureFlagsConfigLogger.error(
                    """
                    Feature flag \(safeKey) has unknown type \
                    \(safeType) and is skipped.
                    """
                )
            }
            if unknownEntries.count > 5 {
                let extra = unknownEntries.count - 5
                featureFlagsConfigLogger.error(
                    "Feature-flags config skipped \(extra) additional flag(s) with unknown type."
                )
            }
        }
        self.flags = decodedFlags
    }

    private enum CodingKeys: String, CodingKey { case version, flags }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func sanitizeDiagnostic(_ raw: String, maxLength: Int = 128) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxLength))
        var count = 0
        for scalar in raw.unicodeScalars {
            guard count < maxLength else {
                result.append("\u{2026}")
                break
            }
            switch scalar.value {
            case 0x0A, 0x0D, 0x09, 0x00..<0x20, 0x7F, 0x80...0x9F, 0x061C,
                0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069:
                result.append(" ")
            default:
                result.unicodeScalars.append(scalar)
            }
            count += 1
        }
        return result
    }

    func validationErrors() -> [String] {
        guard version == 1 else {
            return ["Unsupported feature-flags config version \(version)."]
        }
        var errors: [String] = []
        if flags.count > Self.maxFlagCount {
            errors.append("Feature-flags config exceeds \(Self.maxFlagCount) flags (got \(flags.count)).")
        }
        for key in flags.keys.sorted() {
            guard let definition = flags[key] else { continue }
            let safeKey = Self.sanitizeDiagnostic(key)
            switch definition {
            case .boolean(let rollout):
                if !(0...100).contains(rollout) {
                    errors.append(
                        "Feature flag '\(safeKey)' has invalid boolean rollout \(rollout) (must be in 0...100)."
                    )
                }
            case .variant(let variants):
                if variants.isEmpty {
                    errors.append("Feature flag '\(safeKey)' has no variants.")
                } else if variants.count > 256 {
                    errors.append("Feature flag '\(safeKey)' exceeds 256 variants.")
                } else if !variants.allSatisfy({ (0...100).contains($0.weight) }) {
                    errors.append("Feature flag '\(safeKey)' has variant weight outside 0...100.")
                } else {
                    let total = variants.reduce(0) { min(101, $0 + $1.weight) }
                    if total > 100 {
                        errors.append(
                            "Feature flag '\(safeKey)' variant weights exceeded 100."
                        )
                    } else if total != 100 {
                        errors.append(
                            "Feature flag '\(safeKey)' variant weights must sum to 100 (got \(total))."
                        )
                    }
                }
            case .value(let value):
                if !value.isFinite {
                    errors.append("Feature flag '\(safeKey)' contains a non-finite Double.")
                }
            }
        }
        return errors
    }

    func validationErrorMessage() -> String? {
        guard !isValid else { return nil }
        return validationErrors().first
    }

    var isValid: Bool {
        guard version == 1, flags.count <= Self.maxFlagCount else { return false }
        for definition in flags.values where !Self.isValidDefinition(definition) {
            return false
        }
        return true
    }

    private static func isValidDefinition(_ definition: FlagDefinition) -> Bool {
        switch definition {
        case .boolean(let rollout):
            return (0...100).contains(rollout)
        case .variant(let variants):
            guard !variants.isEmpty, variants.count <= 256 else { return false }
            var total = 0
            for variant in variants {
                guard (0...100).contains(variant.weight) else { return false }
                total += variant.weight
                if total > 100 { return false }
            }
            return total == 100
        case .value(let value):
            return value.isFinite
        }
    }

    private struct Entry: Decodable {
        let type: String
        let definition: FlagDefinition?

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: FlagDefinition.CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            guard let kind = FlagDefinition.Kind(rawValue: type) else {
                definition = nil
                return
            }
            definition = try FlagDefinition(kind: kind, from: container)
        }
    }
}

/// One flag's definition in the wire format.
public enum FlagDefinition: Sendable, Equatable, Hashable, Codable {
    /// Boolean flag with rollout percentage (0–100).
    case boolean(rollout: Int)
    /// Weighted variant assignment. Weights must sum to 100.
    case variant(variants: [Variant])
    /// Remote-config scalar value.
    case value(FlagValue)

    /// One weighted choice in a variant flag.
    public struct Variant: Sendable, Equatable, Hashable, Codable {
        /// Raw string value decoded into the host's variant enum.
        public let value: String
        /// Weight in `0...100`. Sum of variants must equal `100`.
        public let weight: Int

        /// Creates a variant entry.
        public init(value: String, weight: Int) {
            self.value = value
            self.weight = weight
        }
    }

    fileprivate enum CodingKeys: String, CodingKey { case type, rollout, variants, value }
    fileprivate enum Kind: String { case boolean, variant, value }

    /// Decodes a flag definition by branching on the `type` discriminator.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        guard let kind = Kind(rawValue: type) else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "unknown flag type \(type)"
            )
        }
        try self.init(kind: kind, from: container)
    }

    fileprivate init(
        kind: Kind,
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws {
        switch kind {
        case .boolean:
            let rollout = try container.decode(Int.self, forKey: .rollout)
            guard (0...100).contains(rollout) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .rollout, in: container,
                    debugDescription: "boolean rollout must be in 0...100")
            }
            self = .boolean(rollout: rollout)
        case .variant:
            var variantsContainer = try container.nestedUnkeyedContainer(forKey: .variants)
            if let count = variantsContainer.count, count > 256 {
                throw DecodingError.dataCorruptedError(
                    forKey: .variants,
                    in: container,
                    debugDescription: "variant flag may declare at most 256 variants"
                )
            }
            var variants: [Variant] = []
            if let count = variantsContainer.count {
                variants.reserveCapacity(min(count, 256))
            }
            while !variantsContainer.isAtEnd {
                guard variants.count < 256 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .variants,
                        in: container,
                        debugDescription: "variant flag may declare at most 256 variants"
                    )
                }
                variants.append(try variantsContainer.decode(Variant.self))
            }
            guard !variants.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .variants,
                    in: container,
                    debugDescription: "variant flag has no variants"
                )
            }
            guard variants.allSatisfy({ (0...100).contains($0.weight) }) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .variants,
                    in: container,
                    debugDescription: "variant weights must be in 0...100"
                )
            }
            let total = variants.reduce(0) { min(101, $0 + $1.weight) }
            guard total == 100 else {
                let reason =
                    total > 100
                    ? "variant weights exceeded 100"
                    : "variant weights must sum to 100 (got \(total))"
                throw DecodingError.dataCorruptedError(
                    forKey: .variants,
                    in: container,
                    debugDescription: reason
                )
            }
            self = .variant(variants: variants)
        case .value:
            let value = try container.decode(FlagValue.self, forKey: .value)
            guard value.isFinite else {
                throw DecodingError.dataCorruptedError(
                    forKey: .value,
                    in: container,
                    debugDescription: "FlagValue double must be finite"
                )
            }
            self = .value(value)
        }
    }

    var kindDescription: String {
        switch self {
        case .boolean: "boolean"
        case .variant: "variant"
        case .value: "value"
        }
    }

    /// Encodes the flag definition with its `type` discriminator.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .boolean(let rollout):
            try container.encode(Kind.boolean.rawValue, forKey: .type)
            try container.encode(rollout, forKey: .rollout)
        case .variant(let variants):
            try container.encode(Kind.variant.rawValue, forKey: .type)
            try container.encode(variants, forKey: .variants)
        case .value(let value):
            try container.encode(Kind.value.rawValue, forKey: .type)
            try container.encode(value, forKey: .value)
        }
    }
}
