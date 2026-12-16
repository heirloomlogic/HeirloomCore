//
//  AppGroupDefaults.swift
//  KeyValueStorage
//
//  Platform-aware App Group `UserDefaults` suite resolution and idempotent
//  key migration helpers.
//

public import Foundation

/// Platform-aware helpers for resolving and opening App Group `UserDefaults`
/// suites without trapping.
///
/// Sandboxed macOS apps require a `<TeamID>.<groupIdentifier>` suite name
/// (matching Xcode's `$(TeamIdentifierPrefix)` expansion), whereas iOS,
/// iPadOS, Mac Catalyst, tvOS, watchOS, and visionOS use the bare
/// `<groupIdentifier>` spelling. Passing the wrong spelling silently opens an
/// isolated defaults domain that is not shared with extensions.
public enum AppGroupDefaults: Sendable {
    /// Naming convention used when formatting an App Group suite name.
    public enum SuiteFormat: Sendable, Equatable, Hashable, CaseIterable {
        /// Prefixes the group identifier with `<TeamID>.` (default on macOS).
        case teamPrefixed

        /// Uses the bare group identifier without a Team ID prefix (default on
        /// iOS, iPadOS, Mac Catalyst, tvOS, watchOS, visionOS, and Linux).
        case bare

        /// The default App Group suite format for the current compilation
        /// platform.
        public static var current: Self {
            #if os(macOS)
            .teamPrefixed
            #else
            .bare
            #endif
        }
    }

    /// Formats an App Group suite name for `format`.
    ///
    /// Leading and trailing whitespace is trimmed from both inputs. For
    /// ``SuiteFormat/teamPrefixed``, trailing periods on `teamIdentifier` are
    /// normalized so both `"TEAMID1234"` and Xcode's `$(TeamIdentifierPrefix)`
    /// (`"TEAMID1234."`) produce `"TEAMID1234.<groupIdentifier>"`. If
    /// `groupIdentifier` already begins with `"<TeamID>."`, it is not prefixed
    /// a second time.
    ///
    /// - Parameters:
    ///   - groupIdentifier: The base App Group identifier (for example
    ///     `"group.com.example.app"`).
    ///   - teamIdentifier: The Apple Developer Team ID (for example
    ///     `"TEAMID1234"` or `"TEAMID1234."`). Ignored when `format` is
    ///     ``SuiteFormat/bare``.
    ///   - format: Suite naming format. Defaults to ``SuiteFormat/current``.
    /// - Returns: The formatted suite name, or an empty string if
    ///   `groupIdentifier` is blank.
    public static func suiteName(
        groupIdentifier: String,
        teamIdentifier: String,
        format: SuiteFormat = .current
    ) -> String {
        resolveSuiteName(
            groupIdentifier: groupIdentifier,
            teamIdentifier: teamIdentifier,
            format: format,
            requireValidTeamPrefix: false
        ) ?? ""
    }

    /// Opens the platform-resolved App Group `UserDefaults` suite, returning
    /// `nil` if the inputs are invalid or the suite is unavailable.
    ///
    /// Returns `nil` without trapping when `groupIdentifier` is blank, when
    /// `format` is ``SuiteFormat/teamPrefixed`` and `teamIdentifier` is blank
    /// (preventing silent fallback to an unprefixed suite on macOS), or when
    /// `UserDefaults(suiteName:)` itself returns `nil`. Callers can fall back
    /// to `UserDefaults.standard` when this returns `nil`.
    ///
    /// - Parameters:
    ///   - groupIdentifier: The base App Group identifier (for example
    ///     `"group.com.example.app"`).
    ///   - teamIdentifier: The Apple Developer Team ID (for example
    ///     `"TEAMID1234"` or `"TEAMID1234."`).
    ///   - format: Suite naming format. Defaults to ``SuiteFormat/current``.
    /// - Returns: The opened `UserDefaults` suite, or `nil` if unavailable.
    public static func userDefaults(
        groupIdentifier: String,
        teamIdentifier: String,
        format: SuiteFormat = .current
    ) -> UserDefaults? {
        guard
            let resolvedSuiteName = resolveSuiteName(
                groupIdentifier: groupIdentifier,
                teamIdentifier: teamIdentifier,
                format: format,
                requireValidTeamPrefix: true
            )
        else {
            return nil
        }
        return UserDefaults(suiteName: resolvedSuiteName)
    }

    private static func resolveSuiteName(
        groupIdentifier: String,
        teamIdentifier: String,
        format: SuiteFormat,
        requireValidTeamPrefix: Bool
    ) -> String? {
        let group = trimmed(groupIdentifier)
        guard !group.isEmpty else { return nil }

        switch format {
        case .bare:
            return materialize(group, original: groupIdentifier)
        case .teamPrefixed:
            let team = normalizedTeamIdentifier(teamIdentifier)
            guard !team.isEmpty else {
                return requireValidTeamPrefix ? nil : materialize(group, original: groupIdentifier)
            }
            if let suffix = suffixAfterTeamPrefix(group, team: team) {
                if requireValidTeamPrefix, suffix.isEmpty {
                    return nil
                }
                return materialize(group, original: groupIdentifier)
            }
            return "\(team).\(group)"
        }
    }

    private static func trimmed(_ string: String) -> Substring {
        var slice = string[...]
        while let first = slice.first, first.isWhitespace || first.isNewline {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        return slice
    }

    private static func materialize(_ slice: Substring, original: String) -> String {
        slice.startIndex == original.startIndex && slice.endIndex == original.endIndex
            ? original
            : String(slice)
    }

    private static func normalizedTeamIdentifier(_ teamIdentifier: String) -> Substring {
        var slice = trimmed(teamIdentifier)
        while let last = slice.last, last == "." || last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        return slice
    }

    private static func suffixAfterTeamPrefix(_ group: Substring, team: Substring) -> Substring? {
        guard group.hasPrefix(team) else { return nil }
        let remainder = group.dropFirst(team.count)
        guard remainder.first == "." else { return nil }
        return remainder.dropFirst()
    }
}

extension UserDefaults {
    /// Copies raw `Data` values from `source` for each key in `keys` that does
    /// not already have a stored object in the receiver.
    ///
    /// Existing destination objects of any type are preserved and never
    /// overwritten, and `source` is left unmodified. Calling this method on
    /// every launch is safe and idempotent: subsequent launches return an empty
    /// array once keys have been populated.
    ///
    /// Only `Data` values in `source` are copied, matching the raw JSON `Data`
    /// wire format of ``UserDefaultsKeyValueStore``. Keys absent from `source`
    /// or holding non-`Data` values are skipped.
    ///
    /// - Parameters:
    ///   - source: The `UserDefaults` suite to seed missing values from
    ///     (typically `.standard`).
    ///   - keys: The key names to inspect and copy when missing in the
    ///     receiver.
    /// - Returns: The keys whose raw `Data` values were newly copied, in input
    ///   order without duplicates. Callers can use a non-empty result to log
    ///   migration or reload widget timelines once.
    @discardableResult
    public func seedMissingValues(from source: UserDefaults, keys: [String]) -> [String] {
        guard source !== self, !keys.isEmpty else { return [] }

        var copiedKeys: [String] = []
        for key in keys where object(forKey: key) == nil {
            guard let data = source.object(forKey: key) as? Data else { continue }
            set(data, forKey: key)
            copiedKeys.append(key)
        }
        return copiedKeys
    }
}
