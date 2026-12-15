//
//  FlagEvaluatorTests.swift
//  FeatureFlagsTests
//

import Foundation
import KeyValueStorage
import Testing

@testable import FeatureFlags

@Suite("FlagEvaluator")
struct FlagEvaluatorTests {
    enum Layout: String, Sendable {
        case control
        case compact
    }

    @Test("normalizedIdentity treats nil, empty, and whitespace-only strings as nil")
    func normalizedIdentity() {
        #expect(FlagEvaluator.normalizedIdentity(nil) == nil)
        #expect(FlagEvaluator.normalizedIdentity("") == nil)
        #expect(FlagEvaluator.normalizedIdentity("   \n\t ") == nil)
        #expect(FlagEvaluator.normalizedIdentity("user-1") == "user-1")
    }

    @Test("hydratedConfig honors cacheScope, removes corrupt payloads, and falls back to defaultConfig")
    func cacheHydration() {
        let urlA = URL(static: "https://example.test/flags-a.json")
        let urlB = URL(static: "https://example.test/flags-b.json")
        let serviceA = HTTPFeatureFlagsService(url: urlA)
        let serviceB = HTTPFeatureFlagsService(url: urlB)

        let store = InMemoryKeyValueStore()
        let cachedConfig = FeatureFlagsConfig(version: 1, flags: ["f": .boolean(rollout: 100)])
        store.setValue(
            CachedFeatureFlagsConfig(cacheScope: serviceA.cacheScope, config: cachedConfig),
            for: .featureFlagsConfigV3
        )

        #expect(FlagEvaluator.hydratedConfig(from: store, service: serviceA) == cachedConfig)
        let expectedFallback = FeatureFlagsConfig(version: 1, flags: ["f": .boolean(rollout: 0)])
        #expect(
            FlagEvaluator.hydratedConfig(from: store, service: serviceB, defaultConfig: expectedFallback)
                == expectedFallback
        )

        // Undecodable payloads are cleared on read.
        let corruptStore = InMemoryKeyValueStore([
            KVKey<CachedFeatureFlagsConfig>.featureFlagsConfigV3.name: Data("bad".utf8)
        ])
        #expect(
            FlagEvaluator.hydratedConfig(from: corruptStore, service: serviceA, defaultConfig: expectedFallback)
                == expectedFallback
        )
        #expect(corruptStore.contains(.featureFlagsConfigV3) == false)
    }

    @Test("evaluates local overrides ahead of remote config and respects governance")
    func overridesAndEvaluationPrecedence() {
        let boolFlag = BoolFlag("new_ui", default: false)
        let variantFlag = VariantFlag("layout", default: Layout.control)
        let intFlag = ValueFlag<Int>("max_items", default: 10)

        let config = FeatureFlagsConfig(
            version: 1,
            flags: [
                "new_ui": .boolean(rollout: 100),
                "layout": .variant(
                    variants: [
                        FlagDefinition.Variant(value: "control", weight: 0),
                        FlagDefinition.Variant(value: "compact", weight: 100),
                    ]
                ),
                "max_items": .value(.int(50)),
            ]
        )

        #expect(FlagEvaluator.isEnabled(boolFlag, config: config, bucketingID: "u1") == true)
        #expect(FlagEvaluator.variant(of: variantFlag, config: config, bucketingID: "u1") == .compact)
        #expect(FlagEvaluator.value(of: intFlag, config: config) == 50)

        let overrides: [String: FlagValue] = [
            "new_ui": .bool(false),
            "layout": .string("control"),
            "max_items": .int(5),
        ]
        #expect(
            FlagEvaluator.isEnabled(boolFlag, config: config, localOverrides: overrides, bucketingID: "u1") == false
        )
        #expect(
            FlagEvaluator.variant(of: variantFlag, config: config, localOverrides: overrides, bucketingID: "u1")
                == .control
        )
        #expect(FlagEvaluator.value(of: intFlag, config: config, localOverrides: overrides) == 5)
    }
}
