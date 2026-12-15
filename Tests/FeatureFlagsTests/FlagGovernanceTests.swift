//
//  FlagGovernanceTests.swift
//  FeatureFlagsTests
//

import Foundation
import Testing

@testable import FeatureFlags

@Suite("FlagGovernance")
struct FlagGovernanceTests {
    enum Layout: String { case control, treatment }

    // A fixed clock so tests don't depend on the wall clock.
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static func days(_ n: Double) -> Date { now.addingTimeInterval(n * 86_400) }

    static let current = FlagDescriptor.bool(
        BoolFlag("current"), owner: "growth", expires: days(30), purpose: "still live"
    )
    static let expiredRecently = FlagDescriptor.variant(
        VariantFlag<Layout>("layout", default: .control),
        owner: "checkout", expires: days(-2), purpose: "layout A/B"
    )
    static let expiredLongAgo = FlagDescriptor.value(
        ValueFlag<Int>("max", default: 5), owner: "platform", expires: days(-40), purpose: "cap"
    )

    // MARK: - Factories single-source the key

    @Test("typed factories copy the key from the flag declaration")
    func factoriesSingleSourceKey() {
        #expect(Self.current.key == "current")
        #expect(Self.expiredRecently.key == "layout")
        #expect(Self.expiredLongAgo.key == "max")
    }

    // MARK: - expired(in:asOf:)

    @Test("expired selects only past-expiry flags, oldest first")
    func expiredSelectsAndSorts() {
        let manifest = [Self.current, Self.expiredRecently, Self.expiredLongAgo]
        let expired = FlagGovernance.expired(in: manifest, asOf: Self.now)
        #expect(expired.map(\.key) == ["max", "layout"])
    }

    @Test("a flag is expired the instant it reaches its expiry")
    func boundaryIsExpired() {
        let onTheDot = FlagDescriptor.bool(
            BoolFlag("edge"), owner: "x", expires: Self.now, purpose: "boundary"
        )
        #expect(FlagGovernance.expired(in: [onTheDot], asOf: Self.now).count == 1)
    }

    // MARK: - expirationReport

    @Test("report is nil when every flag is current")
    func reportNilWhenAllCurrent() {
        #expect(FlagGovernance.expirationReport([Self.current], asOf: Self.now) == nil)
    }

    @Test("report names each expired flag and its owner")
    func reportNamesFlagAndOwner() throws {
        let manifest = [Self.current, Self.expiredRecently, Self.expiredLongAgo]
        let report = try #require(FlagGovernance.expirationReport(manifest, asOf: Self.now))
        #expect(report.contains("layout"))
        #expect(report.contains("owner: checkout"))
        #expect(report.contains("max"))
        #expect(report.contains("owner: platform"))
        // The current flag must not appear.
        #expect(!report.contains("current"))
    }

    @Test("date, duplicateKeys, and audit detect expiry, duplicates, and undeclared remote keys")
    func dateDuplicatesAndAudit() {
        let expected = Date(timeIntervalSince1970: 1_767_225_600)  // 2026-01-01T00:00:00Z
        #expect(FlagGovernance.date(year: 2026, month: 1, day: 1) == expected)

        let duplicate = FlagDescriptor.bool(
            BoolFlag("current"),
            owner: "other",
            expires: Self.days(10),
            purpose: "duplicate"
        )
        let manifest = [Self.current, duplicate, Self.expiredRecently]
        #expect(FlagGovernance.duplicateKeys(in: manifest) == ["current"])

        let remoteConfig = FeatureFlagsConfig(
            version: 1,
            flags: [
                "current": .boolean(rollout: 100),
                "shadow_key": .boolean(rollout: 50),
            ]
        )
        let issues = FlagGovernance.audit(manifest, knownConfig: remoteConfig, asOf: Self.now)
        #expect(issues.count == 3)
        #expect(issues.contains { $0.contains("Duplicate") && $0.contains("current") })
        #expect(issues.contains { $0.contains("Expired") && $0.contains("layout") })
        #expect(issues.contains { $0.contains("shadow_key") })
    }

    @Test("audit reports empty and whitespace-only flag keys")
    func auditRejectsEmptyOrWhitespaceKeys() {
        let blankManifest = [
            FlagDescriptor(key: "", owner: "core", expires: Self.days(30), purpose: "blank"),
            FlagDescriptor(key: "   \n ", owner: "ui", expires: Self.days(30), purpose: "spaces"),
        ]
        let issues = FlagGovernance.audit(blankManifest, asOf: Self.now)
        #expect(issues.count == 2)
        #expect(issues.contains { $0.contains("core") && $0.contains("Empty") })
        #expect(issues.contains { $0.contains("ui") && $0.contains("Empty") })
    }

    @Test("invalid calendar dates return .distantPast and audit flags blank owner or purpose")
    func invalidDatesAndBlankOwnerOrPurpose() {
        #expect(FlagGovernance.date(year: 2025, month: 2, day: 29) == .distantPast)
        #expect(FlagGovernance.date(year: 2026, month: 2, day: 30) == .distantPast)
        #expect(FlagGovernance.date(year: 2026, month: 13, day: 1) == .distantPast)

        let manifest = [
            FlagDescriptor(key: "missing_owner", owner: "  ", expires: Self.days(30), purpose: "valid"),
            FlagDescriptor(key: "missing_purpose", owner: "core", expires: Self.days(30), purpose: "\n\t"),
        ]
        let issues = FlagGovernance.audit(manifest, asOf: Self.now)
        #expect(issues.count == 2)
        #expect(issues.contains { $0.contains("missing_owner") && $0.contains("owner") })
        #expect(issues.contains { $0.contains("missing_purpose") && $0.contains("purpose") })
    }

    @Test("audit reports invalid knownConfig invariants")
    func auditReportsInvalidKnownConfig() {
        let manifest = [Self.current]
        let badVersion = FeatureFlagsConfig(version: 2, flags: ["current": .boolean(rollout: 100)])
        #expect(
            FlagGovernance.audit(manifest, knownConfig: badVersion, asOf: Self.now).contains {
                $0.contains("Unsupported feature-flags config version 2")
            }
        )

        let badFlags = FeatureFlagsConfig(
            version: 1,
            flags: [
                "current": .boolean(rollout: 150),
                "ab": .variant(variants: [.init(value: "a", weight: 40), .init(value: "b", weight: 40)]),
            ]
        )
        let issues = FlagGovernance.audit(manifest, knownConfig: badFlags, asOf: Self.now)
        #expect(issues.contains { $0.contains("invalid boolean rollout 150") })
        #expect(issues.contains { $0.contains("variant weights must sum to 100") })
        #expect(issues.contains { $0.contains("Remote config key 'ab' is missing") })
    }

    @Test("audit cross-checks manifest flag types and variant enum arms against knownConfig")
    func auditChecksRemoteTypesAndVariants() {
        let manifest: [FlagDescriptor] = [
            .bool(
                BoolFlag("bool_key"),
                owner: "growth",
                expires: Self.days(30),
                purpose: "bool"
            ),
            .variant(
                VariantFlag<Layout>("variant_key", default: .control),
                owner: "checkout",
                expires: Self.days(30),
                purpose: "variant"
            ),
            .value(
                ValueFlag<Int>("int_key", default: 1),
                owner: "platform",
                expires: Self.days(30),
                purpose: "int"
            ),
        ]

        let mismatchedRemote = FeatureFlagsConfig(
            version: 1,
            flags: [
                "bool_key": .value(.string("yes")),
                "variant_key": .variant(variants: [
                    .init(value: "control", weight: 50),
                    .init(value: "wizard", weight: 50),
                ]),
                "int_key": .value(.string("five")),
            ]
        )
        let issues = FlagGovernance.audit(manifest, knownConfig: mismatchedRemote, asOf: Self.now)
        #expect(issues.count == 3)
        #expect(issues.contains { $0.contains("bool_key") && $0.contains("BoolFlag") })
        #expect(issues.contains { $0.contains("variant_key") && $0.contains("wizard") })
        #expect(issues.contains { $0.contains("int_key") && $0.contains("Int") })

        // Healthy matching config has zero issues, and extreme dates do not trap expirationReport.
        let matchingRemote = FeatureFlagsConfig(
            version: 1,
            flags: [
                "bool_key": .boolean(rollout: 50),
                "variant_key": .variant(variants: [
                    .init(value: "control", weight: 50),
                    .init(value: "treatment", weight: 50),
                ]),
                "int_key": .value(.int(10)),
            ]
        )
        #expect(FlagGovernance.audit(manifest, knownConfig: matchingRemote, asOf: Self.now).isEmpty)

        let extremeExpired = FlagDescriptor.bool(
            BoolFlag("ancient"),
            owner: "ops",
            expires: Date(timeIntervalSinceReferenceDate: -1e20),
            purpose: "ancient"
        )
        #expect(FlagGovernance.expirationReport([extremeExpired], asOf: Self.now) != nil)
    }

    @Test("NaN expiry dates sort deterministically before finite dates and render explicit invalid-date message")
    func nanExpiryDatesSortSafelyAndRenderInvalidDate() throws {
        let nanFlagB = FlagDescriptor.bool(
            BoolFlag("nan_b"),
            owner: "core",
            expires: Date(timeIntervalSinceReferenceDate: .nan),
            purpose: "corrupt b"
        )
        let nanFlagA = FlagDescriptor.bool(
            BoolFlag("nan_a"),
            owner: "core",
            expires: Date(timeIntervalSinceReferenceDate: .nan),
            purpose: "corrupt a"
        )
        let expiredFinite = Self.expiredLongAgo
        let validFuture = Self.current
        let manifest = [expiredFinite, nanFlagB, validFuture, nanFlagA]

        let sorted = FlagGovernance.expired(in: manifest, asOf: Self.now)
        #expect(sorted.map(\.key) == ["nan_a", "nan_b", "max"])

        let report = try #require(FlagGovernance.expirationReport(manifest, asOf: Self.now))
        #expect(report.contains("nan_a"))
        #expect(report.contains("expired (invalid date)"))
        #expect(!report.contains("\(Int(Int32.max))d ago"))
    }
}
