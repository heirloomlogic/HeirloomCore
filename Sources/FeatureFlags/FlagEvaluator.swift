//
//  FlagEvaluator.swift
//  FeatureFlags
//

import Foundation
internal import HeirloomSupport
public import KeyValueStorage

private let flagEvaluatorLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "featureflags")

struct CachedFeatureFlagsConfig: Codable, Equatable, Sendable {
    let cacheScope: String?
    let config: FeatureFlagsConfig
}

extension KVKey where Value == CachedFeatureFlagsConfig {
    // Preserved raw key string for backwards compatibility with existing installs.
    static let featureFlagsConfigV3 = KVKey<CachedFeatureFlagsConfig>("swidux.featureFlags.config.v3")
}

/// Pure, cross-platform evaluator and cache hydrator for ``FeatureFlagsConfig``.
public enum FlagEvaluator {
    /// Normalizes an optional bucketing identity, treating empty or
    /// whitespace-only strings as `nil`.
    public static func normalizedIdentity(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.utf8.contains(where: { $0 > 0x20 && $0 < 0x7F }) {
            return raw
        }
        return raw.contains(where: { !$0.isWhitespace }) ? raw : nil
    }

    /// Hydrates a config from `store` when its `cacheScope` matches `service`,
    /// falling back to validated `defaultConfig` (or ``FeatureFlagsConfig/empty``).
    public static func hydratedConfig(
        from store: any KeyValueStore,
        service: any FeatureFlagsService,
        defaultConfig: FeatureFlagsConfig? = nil
    ) -> FeatureFlagsConfig {
        switch store.lookup(.featureFlagsConfigV3) {
        case .found(let cached)
        where cached.cacheScope == service.cacheScope && cached.config.isValid:
            return cached.config
        case .undecodable:
            _ = store.removeValue(for: .featureFlagsConfigV3)
            return validatedDefaultConfig(defaultConfig)
        default:
            return validatedDefaultConfig(defaultConfig)
        }
    }

    /// Evaluates a boolean flag against `config` and `localOverrides`, falling back to
    /// `flag.defaultValue` when absent or incompatible.
    public static func isEnabled(
        _ flag: BoolFlag,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue] = [:],
        bucketingID: String
    ) -> Bool {
        rawIsEnabled(
            flag,
            config: config,
            localOverrides: localOverrides,
            bucketingID: bucketingID
        ) ?? flag.defaultValue
    }

    /// Evaluates a variant flag against `config` and `localOverrides`, falling back to
    /// `flag.defaultValue` when absent or unknown to `Variant`.
    public static func variant<Variant>(
        of flag: VariantFlag<Variant>,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue] = [:],
        bucketingID: String
    ) -> Variant where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
        rawVariant(
            of: flag,
            config: config,
            localOverrides: localOverrides,
            bucketingID: bucketingID
        ) ?? flag.defaultValue
    }

    /// Evaluates a scalar value flag against `config` and `localOverrides`, falling back to
    /// `flag.defaultValue` when absent or incompatible.
    public static func value<Value: FlagScalar>(
        of flag: ValueFlag<Value>,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue] = [:]
    ) -> Value {
        rawValue(of: flag, config: config, localOverrides: localOverrides) ?? flag.defaultValue
    }

    // MARK: - Optional-returning evaluation (distinguishes evaluated vs fallback)

    static func rawIsEnabled(
        _ flag: BoolFlag,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue],
        bucketingID: String
    ) -> Bool? {
        if case .bool(let v) = localOverrides[flag.key] { return v }
        guard config.version == 1 else { return nil }
        guard case .boolean(let rollout) = config.flags[flag.key] else { return nil }
        #if DEBUG
        if bucketingID.isEmpty {
            let safeKey = FeatureFlagsConfig.sanitizeDiagnostic(flag.key)
            flagEvaluatorLogger.warning(
                """
                Evaluating BoolFlag '\(safeKey)' with an empty bucketingID; \
                seed deviceID at initialization.
                """
            )
        }
        #endif
        return Bucketing.isInRollout(
            bucket: Bucketing.bucket(id: bucketingID, flagKey: flag.key),
            rollout: rollout
        )
    }

    static func rawVariant<Variant>(
        of flag: VariantFlag<Variant>,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue],
        bucketingID: String
    ) -> Variant? where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
        if case .string(let raw) = localOverrides[flag.key],
            let parsed = Variant(rawValue: raw)
        {
            return parsed
        }
        guard config.version == 1 else { return nil }
        guard case .variant(let variants) = config.flags[flag.key], !variants.isEmpty else {
            return nil
        }
        #if DEBUG
        if bucketingID.isEmpty {
            let safeKey = FeatureFlagsConfig.sanitizeDiagnostic(flag.key)
            flagEvaluatorLogger.warning(
                """
                Evaluating VariantFlag '\(safeKey)' with an empty bucketingID; \
                seed deviceID at initialization.
                """
            )
        }
        #endif
        let bucket = Bucketing.bucket(id: bucketingID, flagKey: flag.key)
        guard
            let index = Bucketing.variantIndex(
                bucket: bucket,
                variantWeights: variants.lazy.map { $0.weight }
            )
        else {
            return nil
        }
        return Variant(rawValue: variants[index].value)
    }

    static func rawValue<Value: FlagScalar>(
        of flag: ValueFlag<Value>,
        config: FeatureFlagsConfig,
        localOverrides: [String: FlagValue]
    ) -> Value? {
        if let override = localOverrides[flag.key],
            let coerced: Value = override.scalar()
        {
            return coerced
        }
        guard config.version == 1 else { return nil }
        if case .value(let raw) = config.flags[flag.key],
            let coerced: Value = raw.scalar()
        {
            return coerced
        }
        return nil
    }

    private static func validatedDefaultConfig(
        _ defaultConfig: FeatureFlagsConfig?
    ) -> FeatureFlagsConfig {
        guard let defaultConfig else { return .empty }
        guard !defaultConfig.isValid, let errorMessage = defaultConfig.validationErrorMessage() else {
            return defaultConfig
        }
        flagEvaluatorLogger.error("Ignored invalid defaultConfig during hydration: \(errorMessage)")
        return .empty
    }
}
