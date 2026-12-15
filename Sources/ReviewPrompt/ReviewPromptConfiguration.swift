//
//  ReviewPromptConfiguration.swift
//  ReviewPrompt
//
//  Throttling and eligibility configuration for ReviewPromptController.
//

/// Policy thresholds governing when ``ReviewPromptController`` allows a
/// StoreKit review request.
public struct ReviewPromptConfiguration: Sendable, Equatable, Hashable {
    /// Conservative App Store defaults: at least 3 launches, 3 days since first
    /// launch, 3 positive engagement events, 120-day prompt cooldown, at most
    /// 3 prompts per 365 days, once per app version, and a 24-hour cooldown after
    /// paywall interactions or errors.
    public static let `default` = ReviewPromptConfiguration()

    private static let maxConfigurableDuration: Duration = .seconds(36_500 * 86_400)

    /// Minimum recorded launches before prompting. Clamped to at least `2` so
    /// launch #1 is never eligible, unless ``minimumActiveDays`` is `2` or more,
    /// in which case `0` and `1` are allowed: two distinct calendar days already
    /// rule out prompting on the first day of use.
    public let minimumLaunchCount: Int
    /// Minimum distinct local calendar days recorded with
    /// ``ReviewPromptController/recordActiveDay(in:)`` before prompting
    /// (clamped to `0...30`, the number of days ``ReviewPromptHistory`` retains).
    /// Suits long-running apps, such as macOS menu-bar apps, that are launched
    /// rarely but used daily.
    public let minimumActiveDays: Int
    /// Minimum positive engagement events required since install or the last
    /// review prompt (clamped to at least `1`).
    public let minimumPositiveEvents: Int
    /// Minimum elapsed time after the first recorded launch before prompting.
    public let minimumTimeSinceFirstLaunch: Duration
    /// Minimum elapsed time between consecutive review prompts.
    public let cooldown: Duration
    /// Maximum number of review prompts allowed within a rolling 365-day window
    /// (clamped to at least `1`).
    public let maxPromptsPerYear: Int
    /// When `true`, suppresses additional prompts for an app version that was
    /// already prompted. When the app version string is empty or whitespace
    /// (for example a missing `CFBundleShortVersionString`), this gate is
    /// skipped; ``cooldown`` and ``maxPromptsPerYear`` still apply.
    public let promptOncePerVersion: Bool
    /// Minimum cooldown after a paywall interaction before prompting.
    public let paywallCooldown: Duration
    /// Minimum cooldown after a user-facing or operation error before prompting.
    public let errorCooldown: Duration
    /// Settle delay after scene activation before invoking StoreKit's
    /// `requestReview` so sheet dismissal transitions complete cleanly.
    public let presentationDelay: Duration

    /// Creates a review-prompt throttling configuration.
    ///
    /// - Parameters:
    ///   - minimumLaunchCount: Minimum launches required (clamped to `>= 2`, or
    ///     `>= 0` when `minimumActiveDays >= 2`).
    ///   - minimumActiveDays: Minimum distinct calendar days with recorded
    ///     activity (clamped to `0...30`).
    ///   - minimumPositiveEvents: Minimum positive events required (clamped to `>= 1`).
    ///   - minimumTimeSinceFirstLaunch: Minimum age since first launch (clamped to `[0, 36500 days]`).
    ///   - cooldown: Minimum interval between prompts (clamped to `[0, 36500 days]`).
    ///   - maxPromptsPerYear: Rolling 365-day prompt cap (clamped to `>= 1`).
    ///   - promptOncePerVersion: Suppresses repeat prompts for the same `appVersion`.
    ///   - paywallCooldown: Cooldown following a paywall interaction.
    ///   - errorCooldown: Cooldown following an error.
    ///   - presentationDelay: Delay after active scene confirmation before requesting review.
    public init(
        minimumLaunchCount: Int = 3,
        minimumActiveDays: Int = 0,
        minimumPositiveEvents: Int = 3,
        minimumTimeSinceFirstLaunch: Duration = .seconds(3 * 86_400),
        cooldown: Duration = .seconds(120 * 86_400),
        maxPromptsPerYear: Int = 3,
        promptOncePerVersion: Bool = true,
        paywallCooldown: Duration = .seconds(86_400),
        errorCooldown: Duration = .seconds(86_400),
        presentationDelay: Duration = .milliseconds(600)
    ) {
        let clampedActiveDays = min(max(0, minimumActiveDays), ReviewPromptHistory.maxRetainedActiveDays)
        self.minimumActiveDays = clampedActiveDays
        self.minimumLaunchCount = max(clampedActiveDays >= 2 ? 0 : 2, minimumLaunchCount)
        self.minimumPositiveEvents = max(1, minimumPositiveEvents)
        self.minimumTimeSinceFirstLaunch = Self.clampDuration(minimumTimeSinceFirstLaunch)
        self.cooldown = Self.clampDuration(cooldown)
        self.maxPromptsPerYear = max(1, maxPromptsPerYear)
        self.promptOncePerVersion = promptOncePerVersion
        self.paywallCooldown = Self.clampDuration(paywallCooldown)
        self.errorCooldown = Self.clampDuration(errorCooldown)
        self.presentationDelay = Self.clampDuration(presentationDelay)
    }

    private static func clampDuration(_ value: Duration) -> Duration {
        min(max(.zero, value), maxConfigurableDuration)
    }
}
