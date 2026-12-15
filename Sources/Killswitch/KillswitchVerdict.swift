//
//  KillswitchVerdict.swift
//  Killswitch
//
//  Verdict produced by evaluating a killswitch config.
//

public import Foundation
internal import HeirloomSupport

private let killswitchVerdictLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "killswitch")

/// The result of evaluating the current app version against a killswitch
/// configuration. Fail-open: unparseable data yields `.allowed`.
public enum KillswitchVerdict: Sendable, Equatable, Hashable {
    /// Verdict has not yet been evaluated against any config.
    case unknown
    /// App version is permitted to run.
    case allowed
    /// App version is blocked with optional UI copy and update link.
    case blocked(title: String?, message: String?, updateURL: URL?)

    /// Evaluates the given config against `currentVersionString`.
    public static func evaluate(
        _ config: KillswitchConfig,
        against currentVersionString: String
    ) -> KillswitchVerdict {
        guard config.version == 1 else {
            killswitchVerdictLogger.error(
                "Unsupported killswitch config version \(config.version) — killswitch fails open, verdict .allowed."
            )
            return .allowed
        }
        let rules = config.parsedRules()
        for rule in rules.malformed.prefix(5) {
            let safeRule = Self.sanitizeDiagnostic(rule)
            killswitchVerdictLogger.error(
                """
                Killswitch config rule \(safeRule) is not strict \
                major.minor.patch SemVer (ranges: a.b.c..<x.y.z, lower < upper) — \
                the rule is ignored.
                """
            )
        }
        if rules.malformed.count > 5 {
            killswitchVerdictLogger.error(
                "Skipped \(rules.malformed.count - 5) additional malformed killswitch config rule(s)."
            )
        }
        guard let currentVersion = SemanticVersion(tolerant: currentVersionString) else {
            let safeVersion = Self.sanitizeDiagnostic(currentVersionString)
            killswitchVerdictLogger.error(
                """
                Unparseable app version '\(safeVersion)' — \
                killswitch fails open, verdict .allowed.
                """
            )
            return .allowed
        }

        func blockedVerdict() -> KillswitchVerdict {
            .blocked(
                title: config.blockedTitle,
                message: config.blockedMessage,
                updateURL: config.updateURL.flatMap(URL.init(string:))
            )
        }

        if let minVersion = rules.minimumSupportedVersion, currentVersion < minVersion {
            return blockedVerdict()
        }

        if rules.blockedVersions.contains(currentVersion) {
            return blockedVerdict()
        }

        if rules.blockedRanges.contains(where: { $0.contains(currentVersion) }) {
            return blockedVerdict()
        }

        return .allowed
    }

    /// `true` when the verdict is `.blocked`.
    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    /// The blocked verdict's update URL, validated against safe update schemes
    /// without embedded credentials.
    public var openableUpdateURL: URL? {
        validatedOpenableURL(allowedSchemes: Self.openableSchemes)
    }

    var defaultPlatformOpenableUpdateURL: URL? {
        validatedOpenableURL(allowedSchemes: Self.defaultPlatformSchemes)
    }

    private func validatedOpenableURL(allowedSchemes: Set<String>) -> URL? {
        guard case .blocked(_, _, let url) = self,
            let url,
            url.user == nil,
            url.password == nil,
            url.user(percentEncoded: true) == nil,
            url.password(percentEncoded: true) == nil,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
            components.user == nil,
            components.password == nil,
            components.percentEncodedUser == nil,
            components.percentEncodedPassword == nil,
            let scheme = components.scheme?.lowercased(),
            allowedSchemes.contains(scheme),
            let componentsHost = components.percentEncodedHost ?? components.host,
            !componentsHost.isEmpty,
            let host = url.host(),
            !host.isEmpty
        else { return nil }
        return url
    }

    private static let openableSchemes: Set<String> = ["https", "itms-apps", "macappstore"]

    #if os(watchOS)
    private static let defaultPlatformSchemes: Set<String> = []
    #elseif os(tvOS)
    private static let defaultPlatformSchemes: Set<String> = ["itms-apps"]
    #elseif os(macOS) || targetEnvironment(macCatalyst)
    private static let defaultPlatformSchemes: Set<String> = ["https", "itms-apps", "macappstore"]
    #else
    private static let defaultPlatformSchemes: Set<String> = ["https", "itms-apps"]
    #endif

    static func sanitizeDiagnostic(_ text: String, maxLength: Int = 128) -> String {
        var result = ""
        result.reserveCapacity(min(text.count, maxLength))
        var count = 0
        for scalar in text.unicodeScalars {
            guard count < maxLength else {
                result.append("\u{2026}")
                break
            }
            switch scalar.value {
            case 0x0A:
                result.append("\\n")
            case 0x0D:
                result.append("\\r")
            case 0x09:
                result.append("\\t")
            case 0x00..<0x20, 0x7F, 0x80...0x9F, 0x061C, 0x200E, 0x200F, 0x2028, 0x2029,
                0x202A...0x202E, 0x2066...0x2069:
                result.append(" ")
            default:
                result.unicodeScalars.append(scalar)
            }
            count += 1
        }
        return result
    }
}
