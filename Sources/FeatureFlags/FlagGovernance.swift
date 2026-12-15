//
//  FlagGovernance.swift
//  FeatureFlags
//

public import Foundation

/// Required governance metadata for one feature flag.
public struct FlagDescriptor: Sendable, Equatable, Hashable {
    /// Wire-format key, copied from the typed flag key.
    public let key: String
    /// The person or team responsible for retiring this flag.
    public let owner: String
    /// The date on or after which the flag is considered expired.
    public let expires: Date
    /// A short description of what the flag gates.
    public let purpose: String
    private let expectedTypeTag: ObjectIdentifier?
    private let remoteValidator: (@Sendable (String, FlagDefinition) -> [String])?

    /// Creates a descriptor directly. Prefer the typed factories so the key
    /// stays single-sourced from the flag declaration.
    public init(key: String, owner: String, expires: Date, purpose: String) {
        self.key = key
        self.owner = owner
        self.expires = expires
        self.purpose = purpose
        self.expectedTypeTag = nil
        self.remoteValidator = nil
    }

    private init(
        key: String,
        owner: String,
        expires: Date,
        purpose: String,
        expectedTypeTag: ObjectIdentifier,
        remoteValidator: @escaping @Sendable (String, FlagDefinition) -> [String]
    ) {
        self.key = key
        self.owner = owner
        self.expires = expires
        self.purpose = purpose
        self.expectedTypeTag = expectedTypeTag
        self.remoteValidator = remoteValidator
    }

    /// Compares descriptors by governance fields and expected flag type tag.
    public static func == (lhs: FlagDescriptor, rhs: FlagDescriptor) -> Bool {
        lhs.key == rhs.key
            && lhs.owner == rhs.owner
            && lhs.expires == rhs.expires
            && lhs.purpose == rhs.purpose
            && lhs.expectedTypeTag == rhs.expectedTypeTag
    }

    /// Hashes governance fields and expected flag type tag matching equality.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(owner)
        hasher.combine(expires)
        hasher.combine(purpose)
        hasher.combine(expectedTypeTag)
    }

    fileprivate func validateRemote(definition: FlagDefinition) -> [String] {
        remoteValidator?(key, definition) ?? []
    }
}

extension FlagDescriptor {
    /// Describes a ``BoolFlag``, single-sourcing the key from the typed flag.
    public static func bool(
        _ flag: BoolFlag,
        owner: String,
        expires: Date,
        purpose: String
    ) -> FlagDescriptor {
        FlagDescriptor(
            key: flag.key,
            owner: owner,
            expires: expires,
            purpose: purpose,
            expectedTypeTag: ObjectIdentifier(BoolFlag.self)
        ) { key, definition in
            guard case .boolean = definition else {
                return [
                    "Flag '\(key)' is declared as BoolFlag, but remote config defines \(definition.kindDescription)."
                ]
            }
            return []
        }
    }

    /// Describes a ``VariantFlag``, single-sourcing the key from the typed flag.
    public static func variant<Variant>(
        _ flag: VariantFlag<Variant>,
        owner: String,
        expires: Date,
        purpose: String
    ) -> FlagDescriptor {
        FlagDescriptor(
            key: flag.key,
            owner: owner,
            expires: expires,
            purpose: purpose,
            expectedTypeTag: ObjectIdentifier(VariantFlag<Variant>.self)
        ) { key, definition in
            guard case .variant(let variants) = definition else {
                return [
                    "Flag '\(key)' is declared as VariantFlag<\(Variant.self)>, but remote config defines \(definition.kindDescription)."
                ]
            }
            var issues: [String] = []
            for entry in variants where Variant(rawValue: entry.value) == nil {
                issues.append(
                    "VariantFlag '\(key)' remote config defines unknown variant '\(entry.value)' for \(Variant.self)."
                )
            }
            return issues
        }
    }

    /// Describes a ``ValueFlag``, single-sourcing the key from the typed flag.
    public static func value<Value>(
        _ flag: ValueFlag<Value>,
        owner: String,
        expires: Date,
        purpose: String
    ) -> FlagDescriptor {
        FlagDescriptor(
            key: flag.key,
            owner: owner,
            expires: expires,
            purpose: purpose,
            expectedTypeTag: ObjectIdentifier(ValueFlag<Value>.self)
        ) { key, definition in
            guard case .value(let raw) = definition else {
                return [
                    "Flag '\(key)' is declared as ValueFlag<\(Value.self)>, but remote config defines \(definition.kindDescription)."
                ]
            }
            guard Value(flagValue: raw) != nil else {
                return [
                    "ValueFlag '\(key)' expects \(Value.self), but remote config supplies incompatible value \(raw)."
                ]
            }
            return []
        }
    }
}

/// Governance checks over a flag manifest.
public enum FlagGovernance {
    /// Builds a UTC midnight `Date` from Gregorian calendar components for
    /// deterministic flag expiry deadlines.
    public static func date(year: Int, month: Int, day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: year, month: month, day: day, hour: 0, minute: 0, second: 0)
        guard components.isValidDate(in: calendar),
            let resolved = calendar.date(from: components)
        else { return .distantPast }
        return resolved
    }

    /// Returns duplicate flag keys appearing more than once in `manifest`, sorted ascending.
    public static func duplicateKeys(in manifest: [FlagDescriptor]) -> [String] {
        var seen: Set<String> = []
        var duplicates: Set<String> = []
        for descriptor in manifest where !seen.insert(descriptor.key).inserted {
            duplicates.insert(descriptor.key)
        }
        return duplicates.sorted()
    }

    /// Runs a comprehensive manifest audit checking for duplicate keys, expired
    /// flags, and optional remote config schema, key coverage, type matching,
    /// and variant arm compatibility.
    public static func audit(
        _ manifest: [FlagDescriptor],
        knownConfig: FeatureFlagsConfig? = nil,
        asOf now: Date = Date()
    ) -> [String] {
        var issues: [String] = []
        for descriptor in manifest {
            if descriptor.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Empty or whitespace-only flag key in manifest (owner: \(descriptor.owner)).")
            }
            if descriptor.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Empty or whitespace-only owner for flag '\(descriptor.key)' in manifest.")
            }
            if descriptor.purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Empty or whitespace-only purpose for flag '\(descriptor.key)' in manifest.")
            }
        }
        for key in duplicateKeys(in: manifest) {
            issues.append("Duplicate flag key '\(key)' in manifest.")
        }
        for descriptor in expired(in: manifest, asOf: now) {
            issues.append(
                "Expired flag '\(descriptor.key)' (owner: \(descriptor.owner)): \(descriptor.purpose)"
            )
        }
        if let knownConfig {
            issues.append(contentsOf: knownConfig.validationErrors())
            var descriptorsByKey: [String: FlagDescriptor] = [:]
            descriptorsByKey.reserveCapacity(manifest.count)
            for descriptor in manifest where descriptorsByKey[descriptor.key] == nil {
                descriptorsByKey[descriptor.key] = descriptor
            }
            for key in knownConfig.flags.keys.sorted() {
                guard let definition = knownConfig.flags[key] else { continue }
                guard let descriptor = descriptorsByKey[key] else {
                    issues.append("Remote config key '\(key)' is missing from the FlagDescriptor manifest.")
                    continue
                }
                issues.append(contentsOf: descriptor.validateRemote(definition: definition))
            }
        }
        return issues
    }

    /// Returns the descriptors that have reached or passed their expiry,
    /// oldest-expired first.
    public static func expired(
        in manifest: [FlagDescriptor],
        asOf now: Date = Date()
    ) -> [FlagDescriptor] {
        let nowInterval = now.timeIntervalSinceReferenceDate
        return
            manifest
            .filter { descriptor in
                let expiryInterval = descriptor.expires.timeIntervalSinceReferenceDate
                guard expiryInterval.isFinite, nowInterval.isFinite else { return true }
                return now >= descriptor.expires
            }
            .sorted { lhs, rhs in
                let leftInterval = lhs.expires.timeIntervalSinceReferenceDate
                let rightInterval = rhs.expires.timeIntervalSinceReferenceDate
                if leftInterval.isNaN || rightInterval.isNaN {
                    if leftInterval.isNaN != rightInterval.isNaN { return leftInterval.isNaN }
                    return lhs.key < rhs.key
                }
                if leftInterval != rightInterval { return leftInterval < rightInterval }
                return lhs.key < rhs.key
            }
    }

    /// A human-readable report naming every expired flag and its owner, or
    /// `nil` when all flags are still current.
    public static func expirationReport(
        _ manifest: [FlagDescriptor],
        asOf now: Date = Date()
    ) -> String? {
        let expired = expired(in: manifest, asOf: now)
        guard !expired.isEmpty else { return nil }

        let lines = expired.map { descriptor -> String in
            let expiryInterval = descriptor.expires.timeIntervalSinceReferenceDate
            let elapsedSeconds = now.timeIntervalSince(descriptor.expires)
            guard expiryInterval.isFinite, elapsedSeconds.isFinite else {
                return "• \(descriptor.key) — owner: \(descriptor.owner) — "
                    + "expired (invalid date) — \(descriptor.purpose)"
            }
            let days = Int(
                clamping: Int64(max(0.0, min(elapsedSeconds / 86_400, Double(Int32.max))))
            )
            return "• \(descriptor.key) — owner: \(descriptor.owner) — "
                + "expired \(days)d ago — \(descriptor.purpose)"
        }
        return "Expired feature flags (retire or extend the expiry):\n"
            + lines.joined(separator: "\n")
    }
}
