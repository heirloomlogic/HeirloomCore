//
//  ReviewPromptHistory.swift
//  ReviewPrompt
//
//  Persisted prompt history and pure eligibility evaluation logic.
//

public import Foundation
internal import HeirloomSupport
public import KeyValueStorage

extension KVKey where Value == ReviewPromptHistory {
    /// Default ``KeyValueStorage/KeyValueStore`` key storing
    /// ``ReviewPromptHistory``.
    public static let reviewPromptHistory = KVKey<ReviewPromptHistory>(
        "heirloom.reviewPrompt.history.v1"
    )
}

/// Outcome of evaluating whether ``ReviewPromptController`` may present a
/// StoreKit review prompt right now.
public enum ReviewPromptEligibility: Sendable, Equatable, Hashable {
    /// All launch, engagement, cooldown, and platform preconditions are met.
    case eligible
    /// Review requests are unavailable on the current platform (for example
    /// tvOS, watchOS, or Linux).
    case unsupportedPlatform
    /// The backing store could not be read (for example a locked Keychain
    /// before first unlock); prompting fails closed to avoid resetting history.
    case storeUnreadable
    /// Prompting is turned off with ``ReviewPromptController/isEnabled``.
    case disabled
    /// Suppresses prompting for the remainder of the current app session.
    case suppressedForSession
    /// Fewer launches have been recorded than required.
    case insufficientLaunches(current: Int, required: Int)
    /// Fewer distinct calendar days with activity have been recorded than required.
    case insufficientActiveDays(current: Int, required: Int)
    /// Not enough time has passed since the first recorded launch.
    case insufficientTimeSinceFirstLaunch(remaining: Duration)
    /// Fewer positive events have been recorded since the last prompt than required.
    case insufficientPositiveEvents(current: Int, required: Int)
    /// A prompt has already been shown for `version`.
    case alreadyPromptedForVersion(String)
    /// Minimum cooldown between consecutive prompts has not elapsed.
    case inCooldown(remaining: Duration)
    /// Rolling 365-day prompt cap has been reached.
    case annualLimitReached(count: Int, limit: Int)
    /// A paywall interaction occurred within ``ReviewPromptConfiguration/paywallCooldown``.
    case suppressedAfterPaywall(remaining: Duration)
    /// An error was recorded within ``ReviewPromptConfiguration/errorCooldown``.
    case suppressedAfterError(remaining: Duration)

    /// `true` only when `self == .eligible`.
    public var isEligible: Bool { self == .eligible }
}

/// Persisted review-prompt telemetry and throttling history.
public struct ReviewPromptHistory: Codable, Sendable, Equatable, Hashable {
    static let rollingYearSeconds: TimeInterval = 365 * 86_400
    static let maxRetainedPromptDates = 32
    /// Number of most recent distinct days kept in ``activeDays``.
    public static let maxRetainedActiveDays = 30

    /// Total recorded app launches.
    public var launchCount: Int
    /// Timestamp of the earliest recorded launch, or `nil` before launch #1.
    public var firstLaunchAt: Date?
    /// Total positive engagement events recorded across all sessions.
    public var positiveEventCount: Int
    /// Positive engagement events recorded since the most recent review prompt.
    public var positiveEventsSinceLastPrompt: Int
    /// Timestamps when a review prompt was requested from StoreKit.
    public var promptDates: [Date]
    /// App marketing version active when the most recent prompt fired, if known.
    public var lastPromptedVersion: String?
    /// Timestamp of the most recent paywall presentation or interaction, if any.
    public var lastPaywallInteractionAt: Date?
    /// Timestamp of the most recent error recorded for suppression, if any.
    public var lastErrorAt: Date?
    /// Distinct local calendar days with recorded activity, as sorted Gregorian
    /// `YYYY-MM-DD` stamps, keeping the newest ``maxRetainedActiveDays``.
    public private(set) var activeDays: [String]

    private enum CodingKeys: String, CodingKey {
        case launchCount
        case firstLaunchAt
        case positiveEventCount
        case positiveEventsSinceLastPrompt
        case promptDates
        case lastPromptedVersion
        case lastPaywallInteractionAt
        case lastErrorAt
        case activeDays
    }

    /// Creates a review-prompt history record.
    public init(
        launchCount: Int = 0,
        firstLaunchAt: Date? = nil,
        positiveEventCount: Int = 0,
        positiveEventsSinceLastPrompt: Int = 0,
        promptDates: [Date] = [],
        lastPromptedVersion: String? = nil,
        lastPaywallInteractionAt: Date? = nil,
        lastErrorAt: Date? = nil,
        activeDays: [String] = []
    ) {
        self.launchCount = max(0, launchCount)
        self.firstLaunchAt = firstLaunchAt
        self.positiveEventCount = max(0, positiveEventCount)
        self.positiveEventsSinceLastPrompt = max(0, positiveEventsSinceLastPrompt)
        self.promptDates = promptDates
        self.lastPromptedVersion = lastPromptedVersion
        self.lastPaywallInteractionAt = lastPaywallInteractionAt
        self.lastErrorAt = lastErrorAt
        self.activeDays = Self.normalizedActiveDays(activeDays)
    }

    /// Decodes persisted history with defaults for forward compatibility.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.launchCount = max(0, try container.decodeIfPresent(Int.self, forKey: .launchCount) ?? 0)
        self.firstLaunchAt = try container.decodeIfPresent(Date.self, forKey: .firstLaunchAt)
        self.positiveEventCount = max(
            0,
            try container.decodeIfPresent(Int.self, forKey: .positiveEventCount) ?? 0
        )
        self.positiveEventsSinceLastPrompt = max(
            0,
            try container.decodeIfPresent(Int.self, forKey: .positiveEventsSinceLastPrompt) ?? 0
        )
        self.promptDates = try container.decodeIfPresent([Date].self, forKey: .promptDates) ?? []
        self.lastPromptedVersion = try container.decodeIfPresent(
            String.self,
            forKey: .lastPromptedVersion
        )
        self.lastPaywallInteractionAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastPaywallInteractionAt
        )
        self.lastErrorAt = try container.decodeIfPresent(Date.self, forKey: .lastErrorAt)
        self.activeDays = Self.normalizedActiveDays(
            try container.decodeIfPresent([String].self, forKey: .activeDays) ?? []
        )
    }

    /// Evaluates eligibility against `configuration` at `now` for `appVersion`.
    ///
    /// - Parameters:
    ///   - configuration: Throttling thresholds to enforce.
    ///   - appVersion: Current app marketing version (`CFBundleShortVersionString`).
    ///   - now: Reference wall-clock timestamp.
    /// - Returns: `.eligible` or the highest-priority unmet condition.
    public func evaluate(
        configuration: ReviewPromptConfiguration = .default,
        appVersion: String = "",
        now: Date = Date()
    ) -> ReviewPromptEligibility {
        if launchCount < configuration.minimumLaunchCount {
            return .insufficientLaunches(
                current: launchCount,
                required: configuration.minimumLaunchCount
            )
        }

        if activeDays.count < configuration.minimumActiveDays {
            return .insufficientActiveDays(
                current: activeDays.count,
                required: configuration.minimumActiveDays
            )
        }

        if configuration.minimumTimeSinceFirstLaunch > .zero {
            guard let firstLaunchAt else {
                return .insufficientTimeSinceFirstLaunch(
                    remaining: configuration.minimumTimeSinceFirstLaunch
                )
            }
            if let remaining = Self.remainingDuration(
                since: firstLaunchAt,
                required: configuration.minimumTimeSinceFirstLaunch,
                now: now
            ) {
                return .insufficientTimeSinceFirstLaunch(remaining: remaining)
            }
        }

        if configuration.paywallCooldown > .zero,
            let lastPaywallInteractionAt,
            let remaining = Self.remainingDuration(
                since: lastPaywallInteractionAt,
                required: configuration.paywallCooldown,
                now: now
            )
        {
            return .suppressedAfterPaywall(remaining: remaining)
        }

        if configuration.errorCooldown > .zero,
            let lastErrorAt,
            let remaining = Self.remainingDuration(
                since: lastErrorAt,
                required: configuration.errorCooldown,
                now: now
            )
        {
            return .suppressedAfterError(remaining: remaining)
        }

        if positiveEventsSinceLastPrompt < configuration.minimumPositiveEvents {
            return .insufficientPositiveEvents(
                current: positiveEventsSinceLastPrompt,
                required: configuration.minimumPositiveEvents
            )
        }

        // An empty version cannot be compared, so the per-version gate is
        // skipped; cooldown and the annual cap below still bound prompting.
        let normalizedVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if configuration.promptOncePerVersion,
            !normalizedVersion.isEmpty,
            lastPromptedVersion == normalizedVersion
        {
            return .alreadyPromptedForVersion(normalizedVersion)
        }

        let recentPromptCount = promptDates.count { date in
            now.timeIntervalSince(date) < Self.rollingYearSeconds
        }
        if recentPromptCount >= configuration.maxPromptsPerYear {
            return .annualLimitReached(
                count: recentPromptCount,
                limit: configuration.maxPromptsPerYear
            )
        }

        if configuration.cooldown > .zero,
            let lastPromptDate = promptDates.max(),
            let remaining = Self.remainingDuration(
                since: lastPromptDate,
                required: configuration.cooldown,
                now: now
            )
        {
            return .inCooldown(remaining: remaining)
        }

        return .eligible
    }

    mutating func recordPrompt(at date: Date, appVersion: String) {
        var updatedDates = promptDates.filter { existing in
            date.timeIntervalSince(existing) < Self.rollingYearSeconds
        }
        updatedDates.append(date)
        updatedDates.sort()
        if updatedDates.count > Self.maxRetainedPromptDates {
            updatedDates.removeFirst(updatedDates.count - Self.maxRetainedPromptDates)
        }
        promptDates = updatedDates
        positiveEventsSinceLastPrompt = 0
        let normalizedVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedVersion.isEmpty {
            lastPromptedVersion = normalizedVersion
        }
    }

    /// Adds `stamp` to ``activeDays``.
    ///
    /// - Returns: `true` when `stamp` is new and still within the retained window.
    mutating func recordActiveDay(_ stamp: String) -> Bool {
        guard !activeDays.contains(stamp) else { return false }
        let updated = Self.normalizedActiveDays(activeDays + [stamp])
        guard updated.contains(stamp) else { return false }
        activeDays = updated
        return true
    }

    /// Locale-independent Gregorian `YYYY-MM-DD` stamp for `date` in `timeZone`.
    static func dayStamp(for date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(padded(components.year ?? 0, width: 4))-\(padded(components.month ?? 1, width: 2))-"
            + padded(components.day ?? 1, width: 2)
    }

    private static func padded(_ value: Int, width: Int) -> String {
        let digits = String(abs(value))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func normalizedActiveDays(_ stamps: [String]) -> [String] {
        let sorted = Set(stamps.filter(isValidDayStamp)).sorted()
        return Array(sorted.suffix(maxRetainedActiveDays))
    }

    private static func isValidDayStamp(_ stamp: String) -> Bool {
        let bytes = Array(stamp.utf8)
        guard bytes.count == 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else {
            return false
        }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in bytes[range] {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            return value
        }
        guard let month = number(5..<7), let day = number(8..<10), number(0..<4) != nil else {
            return false
        }
        return (1...12).contains(month) && (1...31).contains(day)
    }

    private static func remainingDuration(
        since anchor: Date,
        required: Duration,
        now: Date
    ) -> Duration? {
        let requiredInterval = required.timeInterval
        let elapsed = now.timeIntervalSince(anchor)
        guard elapsed.isFinite else { return required }
        // Fail closed when wall clock moves backward behind a stored timestamp.
        if elapsed < 0 {
            return required
        }
        guard elapsed < requiredInterval else { return nil }
        return .seconds(max(0, requiredInterval - elapsed))
    }
}
