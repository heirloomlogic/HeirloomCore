//
//  StoreKitPaywallConfiguration.swift
//  StoreKitPaywall
//

#if canImport(StoreKit)
package import Foundation
internal import HeirloomSupport
public import KeyValueStorage
import os

extension KVKey where Value == Date {
    // Preserved raw key strings for backwards compatibility with existing Keychain installs.
    package static let storeKitTrialStartDate = KVKey<Date>(
        "swidux.storekit.trialStartDate.v1"
    )

    package static let storeKitTrialLastSeenDate = KVKey<Date>(
        "swidux.storekit.trialLastSeenDate.v1"
    )
}

package enum StoreKitRuleKind: Sendable {
    case subscription(Set<String>)
    case lifetime(Set<String>)
    case trial(Trial)
    case grandfather(Grandfather)
}

/// Conformance token restricting ``StoreKitPaywallRule`` to built-in rules
/// defined by `StoreKitPaywall`.
@_documentation(visibility: private)
public struct StoreKitPaywallRuleSeal: Sendable {
    package let kind: StoreKitRuleKind

    package init(_ kind: StoreKitRuleKind) {
        self.kind = kind
    }
}

/// A declarative rule accepted inside a ``StoreKitPaywallConfiguration``
/// builder block.
public protocol StoreKitPaywallRule: Sendable {
    /// Internal conformance witness preventing external conformances.
    @_documentation(visibility: private)
    var ruleSeal: StoreKitPaywallRuleSeal { get }
}

/// Declares one or more StoreKit subscription product identifiers that grant
/// `EntitlementSnapshot.isPro`.
public struct Subscription: StoreKitPaywallRule, Equatable, Hashable, Sendable {
    /// StoreKit product identifiers that grant pro subscription access.
    public let productIDs: Set<String>

    /// Internal conformance witness for builder accumulation.
    @_documentation(visibility: private)
    public var ruleSeal: StoreKitPaywallRuleSeal {
        StoreKitPaywallRuleSeal(.subscription(productIDs))
    }

    /// Declares one or more subscription product identifiers.
    public init(_ first: String, _ rest: String...) {
        self.productIDs = Set([first] + rest)
    }

    /// Declares subscription product identifiers from a sequence.
    public init(_ productIDs: some Sequence<String>) {
        self.productIDs = Set(productIDs)
    }
}

/// Declares one or more StoreKit non-consumable product identifiers that grant
/// `EntitlementSnapshot.hasPermanentLicense`.
public struct Lifetime: StoreKitPaywallRule, Equatable, Hashable, Sendable {
    /// StoreKit product identifiers that grant a permanent/lifetime license.
    public let productIDs: Set<String>

    /// Internal conformance witness for builder accumulation.
    @_documentation(visibility: private)
    public var ruleSeal: StoreKitPaywallRuleSeal {
        StoreKitPaywallRuleSeal(.lifetime(productIDs))
    }

    /// Declares one or more lifetime product identifiers.
    public init(_ first: String, _ rest: String...) {
        self.productIDs = Set([first] + rest)
    }

    /// Declares lifetime product identifiers from a sequence.
    public init(_ productIDs: some Sequence<String>) {
        self.productIDs = Set(productIDs)
    }
}

/// Where an app-level free trial's start date is anchored.
public struct TrialAnchor: Sendable {
    enum Storage: Sendable {
        case appTransaction(fallbackStore: any SecureKeyValueStore)
        case keyValueStore(any SecureKeyValueStore)
    }

    let storage: Storage

    private init(_ storage: Storage) {
        self.storage = storage
    }

    /// Anchors the trial start to Apple-signed `AppTransaction.shared`
    /// (`originalPurchaseDate`), without ever triggering an unprompted
    /// `AppTransaction.refresh()` sign-in sheet.
    public static func appTransaction(fallbackStore: any SecureKeyValueStore) -> TrialAnchor {
        TrialAnchor(.appTransaction(fallbackStore: fallbackStore))
    }

    /// Anchors the trial start to the first-launch timestamp recorded in the
    /// provided `SecureKeyValueStore`.
    public static func keyValueStore(_ store: any SecureKeyValueStore) -> TrialAnchor {
        TrialAnchor(.keyValueStore(store))
    }
}

/// Configures an app-level full-access free trial window.
public struct Trial: StoreKitPaywallRule, Sendable {
    /// Length of the trial window (clamped to non-negative).
    public let duration: Duration
    /// Source of truth for when the user's trial began.
    public let anchor: TrialAnchor
    /// Maximum backward clock skew tolerated before treating a trial as
    /// expired. Defaults to 60 seconds.
    public let clockSkewTolerance: Duration

    /// Internal conformance witness for builder accumulation.
    @_documentation(visibility: private)
    public var ruleSeal: StoreKitPaywallRuleSeal {
        StoreKitPaywallRuleSeal(.trial(self))
    }

    /// Creates a trial configuration.
    public init(
        duration: Duration,
        anchor: TrialAnchor,
        clockSkewTolerance: Duration = .seconds(60)
    ) {
        self.duration = duration < .zero ? .zero : duration
        self.anchor = anchor
        self.clockSkewTolerance = clockSkewTolerance < .zero ? .zero : clockSkewTolerance
    }

    /// Creates a trial lasting `count` days (24-hour periods), clamped to `[0, 36_500]`.
    public static func days(_ count: Int, anchor: TrialAnchor) -> Trial {
        let clamped = min(max(0, count), 36_500)
        return Trial(duration: .seconds(Int64(clamped) * 86_400), anchor: anchor)
    }

    /// Creates a trial lasting `count` weeks (7-day periods), clamped to `[0, 5_200]`.
    public static func weeks(_ count: Int, anchor: TrialAnchor) -> Trial {
        let clamped = min(max(0, count), 5_200)
        return Trial(duration: .seconds(Int64(clamped) * 7 * 86_400), anchor: anchor)
    }

    /// Returns a copy of this trial with a different ``TrialAnchor``.
    public func anchored(_ anchor: TrialAnchor) -> Trial {
        Trial(duration: duration, anchor: anchor, clockSkewTolerance: clockSkewTolerance)
    }

    /// Returns a copy of this trial with a custom backward clock-skew tolerance.
    public func clockSkewTolerance(_ tolerance: Duration) -> Trial {
        Trial(duration: duration, anchor: anchor, clockSkewTolerance: tolerance)
    }

    var durationInterval: TimeInterval {
        let interval = duration.timeInterval
        return interval.isFinite ? max(0, interval) : 0
    }

    var clockSkewToleranceInterval: TimeInterval {
        let interval = clockSkewTolerance.timeInterval
        return interval.isFinite ? max(0, interval) : 0
    }
}

/// Grants `EntitlementSnapshot.hasPermanentLicense` to users whose
/// Apple-signed `AppTransaction.originalAppVersion` is strictly earlier than
/// the configured platform cutoff and whose `AppTransaction.revocationDate`
/// is `nil`.
public struct Grandfather: StoreKitPaywallRule, Equatable, Hashable, Sendable {
    /// Exclusive iOS (`CFBundleVersion`) build-number cutoff.
    public let iOSBuildBefore: String?
    /// Exclusive macOS and Mac Catalyst (`CFBundleShortVersionString`)
    /// marketing-version cutoff.
    public let macOSVersionBefore: String?
    /// Exclusive tvOS (`CFBundleVersion`) build-number cutoff.
    public let tvOSBuildBefore: String?
    /// Exclusive visionOS (`CFBundleVersion`) build-number cutoff.
    public let visionOSBuildBefore: String?

    /// Internal conformance witness for builder accumulation.
    @_documentation(visibility: private)
    public var ruleSeal: StoreKitPaywallRuleSeal {
        StoreKitPaywallRuleSeal(.grandfather(self))
    }

    /// Creates a grandfathering rule with explicit per-platform cutoffs,
    /// starting with an iOS cutoff.
    public init(
        iOSBuildBefore: String,
        macOSVersionBefore: String? = nil,
        tvOSBuildBefore: String? = nil,
        visionOSBuildBefore: String? = nil
    ) {
        self.init(
            validatedIOSBuildBefore: iOSBuildBefore,
            macOSVersionBefore: macOSVersionBefore,
            tvOSBuildBefore: tvOSBuildBefore,
            visionOSBuildBefore: visionOSBuildBefore
        )
    }

    /// Creates a grandfathering rule with explicit per-platform cutoffs,
    /// starting with a macOS/Mac Catalyst cutoff.
    public init(
        macOSVersionBefore: String,
        tvOSBuildBefore: String? = nil,
        visionOSBuildBefore: String? = nil
    ) {
        self.init(
            validatedIOSBuildBefore: nil,
            macOSVersionBefore: macOSVersionBefore,
            tvOSBuildBefore: tvOSBuildBefore,
            visionOSBuildBefore: visionOSBuildBefore
        )
    }

    /// Creates a grandfathering rule with explicit per-platform cutoffs,
    /// starting with a tvOS cutoff.
    public init(
        tvOSBuildBefore: String,
        visionOSBuildBefore: String? = nil
    ) {
        self.init(
            validatedIOSBuildBefore: nil,
            macOSVersionBefore: nil,
            tvOSBuildBefore: tvOSBuildBefore,
            visionOSBuildBefore: visionOSBuildBefore
        )
    }

    /// Creates a grandfathering rule with a visionOS cutoff.
    public init(visionOSBuildBefore: String) {
        self.init(
            validatedIOSBuildBefore: nil,
            macOSVersionBefore: nil,
            tvOSBuildBefore: nil,
            visionOSBuildBefore: visionOSBuildBefore
        )
    }

    private init(
        validatedIOSBuildBefore iOSBuildBefore: String?,
        macOSVersionBefore: String?,
        tvOSBuildBefore: String?,
        visionOSBuildBefore: String?
    ) {
        self.iOSBuildBefore = iOSBuildBefore
        self.macOSVersionBefore = macOSVersionBefore
        self.tvOSBuildBefore = tvOSBuildBefore
        self.visionOSBuildBefore = visionOSBuildBefore
        #if DEBUG
        Self.validateCutoffsInDebug([
            ("iOSBuildBefore", iOSBuildBefore),
            ("macOSVersionBefore", macOSVersionBefore),
            ("tvOSBuildBefore", tvOSBuildBefore),
            ("visionOSBuildBefore", visionOSBuildBefore),
        ])
        #endif
    }

    func cutoff(for originalPlatform: StoreKitOriginalPlatform?) -> String? {
        switch originalPlatform {
        case .macOS:
            macOSVersionBefore
        case .iOS:
            iOSBuildBefore
        case .tvOS:
            tvOSBuildBefore
        case .visionOS:
            visionOSBuildBefore
        case .unknown, nil:
            nil
        }
    }

    #if DEBUG
    private static func validateCutoffsInDebug(_ cutoffs: [(label: String, value: String?)]) {
        let logger = Logger(subsystem: "com.heirloomlogic.core", category: "StoreKitPaywall")
        for (label, value) in cutoffs {
            guard let value, !StoreKitAppVersion.isValid(value) else { continue }
            logger.warning(
                "Grandfather \(label, privacy: .public) cutoff '\(value, privacy: .public)' is malformed and will fail closed at runtime."
            )
        }
    }
    #endif
}

/// Result builder powering ``StoreKitPaywallConfiguration``'s declarative DSL.
@resultBuilder
public enum StoreKitPaywallConfigurationBuilder {
    /// Collects multiple rules into a flat rule array.
    public static func buildBlock(
        _ components: [any StoreKitPaywallRule]...
    ) -> [any StoreKitPaywallRule] {
        components.flatMap { $0 }
    }

    /// Lifts a single ``StoreKitPaywallRule`` into the builder.
    public static func buildExpression(
        _ expression: any StoreKitPaywallRule
    ) -> [any StoreKitPaywallRule] {
        [expression]
    }

    /// Supports `if` statements without an `else` branch.
    public static func buildOptional(
        _ component: [any StoreKitPaywallRule]?
    ) -> [any StoreKitPaywallRule] {
        component ?? []
    }

    /// Supports the first branch of an `if`/`else` or `switch` statement.
    public static func buildEither(
        first component: [any StoreKitPaywallRule]
    ) -> [any StoreKitPaywallRule] {
        component
    }

    /// Supports the second branch of an `if`/`else` or `switch` statement.
    public static func buildEither(
        second component: [any StoreKitPaywallRule]
    ) -> [any StoreKitPaywallRule] {
        component
    }

    /// Supports `for` loops inside the configuration builder.
    public static func buildArray(
        _ components: [[any StoreKitPaywallRule]]
    ) -> [any StoreKitPaywallRule] {
        components.flatMap { $0 }
    }

    /// Supports availability-gated rules inside the configuration builder.
    public static func buildLimitedAvailability(
        _ component: [any StoreKitPaywallRule]
    ) -> [any StoreKitPaywallRule] {
        component
    }
}

/// Declarative configuration for ``StoreKitPaywallService``.
public struct StoreKitPaywallConfiguration: Sendable {
    /// StoreKit product identifiers that grant `EntitlementSnapshot.isPro`.
    public let subscriptionProductIDs: Set<String>
    /// StoreKit product identifiers that grant `EntitlementSnapshot.hasPermanentLicense`.
    public let lifetimeProductIDs: Set<String>
    /// Optional app-level free trial window.
    public let trial: Trial?
    /// Optional grandfathering rule granting permanent access to earlier paid users.
    public let grandfather: Grandfather?

    /// Union of all configured subscription and lifetime product identifiers.
    public var allProductIDs: Set<String> {
        subscriptionProductIDs.union(lifetimeProductIDs)
    }

    /// Creates a configuration directly from explicit fields.
    public init(
        subscriptionProductIDs: Set<String> = [],
        lifetimeProductIDs: Set<String> = [],
        trial: Trial? = nil,
        grandfather: Grandfather? = nil
    ) {
        self.subscriptionProductIDs = subscriptionProductIDs
        self.lifetimeProductIDs = lifetimeProductIDs
        self.trial = trial
        self.grandfather = grandfather
        #if DEBUG
        Self.validateOverlapInDebug(
            subscriptionProductIDs: subscriptionProductIDs,
            lifetimeProductIDs: lifetimeProductIDs
        )
        #endif
    }

    /// Creates a configuration using the declarative DSL.
    public init(@StoreKitPaywallConfigurationBuilder _ content: () -> [any StoreKitPaywallRule]) {
        var subscriptions: Set<String> = []
        var lifetimes: Set<String> = []
        var trial: Trial?
        var grandfather: Grandfather?

        for rule in content() {
            switch rule.ruleSeal.kind {
            case .subscription(let productIDs):
                subscriptions.formUnion(productIDs)
            case .lifetime(let productIDs):
                lifetimes.formUnion(productIDs)
            case .trial(let trialRule):
                trial = trialRule
            case .grandfather(let grandfatherRule):
                grandfather = grandfatherRule
            }
        }

        self.init(
            subscriptionProductIDs: subscriptions,
            lifetimeProductIDs: lifetimes,
            trial: trial,
            grandfather: grandfather
        )
    }

    #if DEBUG
    private static func validateOverlapInDebug(
        subscriptionProductIDs: Set<String>,
        lifetimeProductIDs: Set<String>
    ) {
        let logger = Logger(subsystem: "com.heirloomlogic.core", category: "StoreKitPaywall")
        let overlap = subscriptionProductIDs.intersection(lifetimeProductIDs)
        if !overlap.isEmpty {
            let ids = overlap.sorted().joined(separator: ", ")
            logger.warning(
                """
                StoreKitPaywallConfiguration registered product IDs as both Subscription \
                and Lifetime: \(ids, privacy: .public)
                """
            )
        }
    }

    func warnIfEmptyInDebug() {
        if subscriptionProductIDs.isEmpty
            && lifetimeProductIDs.isEmpty
            && trial == nil
            && grandfather == nil
        {
            Logger(subsystem: "com.heirloomlogic.core", category: "StoreKitPaywall").warning(
                "StoreKitPaywallConfiguration has no products, trial, or grandfathering configured."
            )
        }
    }
    #endif

    /// Preset for a one-time lifetime unlock with an optional app-level free
    /// trial and optional grandfathering rule.
    public static func lifetime(
        productID: String,
        trial: Trial? = nil,
        grandfather: Grandfather? = nil
    ) -> StoreKitPaywallConfiguration {
        StoreKitPaywallConfiguration(
            lifetimeProductIDs: [productID],
            trial: trial,
            grandfather: grandfather
        )
    }

    /// Preset for multiple lifetime product identifiers with an optional
    /// app-level free trial and grandfathering rule.
    public static func lifetime(
        productIDs: some Sequence<String>,
        trial: Trial? = nil,
        grandfather: Grandfather? = nil
    ) -> StoreKitPaywallConfiguration {
        StoreKitPaywallConfiguration(
            lifetimeProductIDs: Set(productIDs),
            trial: trial,
            grandfather: grandfather
        )
    }

    /// Preset for auto-renewable subscriptions, optionally paired with lifetime
    /// unlock products, an app-level trial, and grandfathering.
    public static func subscriptions(
        productIDs: some Sequence<String>,
        lifetimeProductIDs: some Sequence<String> = [],
        trial: Trial? = nil,
        grandfather: Grandfather? = nil
    ) -> StoreKitPaywallConfiguration {
        StoreKitPaywallConfiguration(
            subscriptionProductIDs: Set(productIDs),
            lifetimeProductIDs: Set(lifetimeProductIDs),
            trial: trial,
            grandfather: grandfather
        )
    }
}
#endif
