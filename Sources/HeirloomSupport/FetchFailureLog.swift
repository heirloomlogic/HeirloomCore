//
//  FetchFailureLog.swift
//  HeirloomSupport
//
//  The error log for remote-config channels' failed fetches.
//

package import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Logs a remote-config channel's failed fetches, skipping repeats of the last one.
///
/// Remote-config channels (killswitch, feature flags) fail open when a fetch fails:
/// they hold on to what they had. Without a log line, a wrong endpoint URL or an app ID
/// the server doesn't know stays invisible for the life of the build. Each failure is
/// logged at error level with the endpoint and a summary of the error. The log remembers
/// only the last line it wrote, in memory, so a failure identical to it is skipped until
/// a fetch succeeds.
package final class FetchFailureLog: Sendable {
    private let channel: String
    private let logger: KitLogger
    private let last = Mutex<String?>(nil)

    /// Creates a failure log for a remote-config channel.
    ///
    /// - Parameters:
    ///   - channel: How the line names the channel, such as `"Killswitch"`.
    ///   - category: The logger category under the `com.heirloomlogic.core` subsystem.
    package init(channel: String, category: String) {
        self.channel = channel
        self.logger = KitLogger(subsystem: "com.heirloomlogic.core", category: category)
    }

    /// The line most recently logged since the last success, or `nil`.
    package var lastLogged: String? {
        last.withLock { $0 }
    }

    /// Logs a failed fetch unless it was a cancellation or repeats the last
    /// failure logged.
    ///
    /// - Parameters:
    ///   - error: What the fetch threw.
    ///   - endpoint: Where the fetch went, when the service knows. Logged
    ///     without its query, fragment, or credentials.
    /// - Returns: The line logged, or `nil` if nothing was.
    @discardableResult
    package func failed(_ error: any Error, endpoint: URL?) -> String? {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return nil
        }
        let source = endpoint.map { " from \(Self.loggable($0))" } ?? ""
        let line = """
            \(channel) fetch\(source) failed: \(Self.summary(of: error)). \
            The client keeps the config it already had, if any.
            """
        let isNew = last.withLock { last in
            guard last != line else { return false }
            last = line
            return true
        }
        guard isNew else { return nil }
        logger.error(line)
        return line
    }

    /// Records a successful fetch, so the next failure is logged even if it
    /// matches the last one.
    package func succeeded() {
        last.withLock { $0 = nil }
    }

    /// `url` without its query, fragment, user, or password, which are the
    /// usual places for a token. A token embedded in the path is not removed.
    package static func loggable(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "(unparseable URL)"
        }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? "(unparseable URL)"
    }

    /// A one-line description of `error` that names the cause without exposing
    /// `NSError.userInfo` (which can hold failing URLs, queries, or credentials)
    /// or multi-line / control-character log injections.
    package static func summary(of error: any Error) -> String {
        let raw: String
        if let error = error as? DecodingError {
            let context: DecodingError.Context
            switch error {
            case .typeMismatch(_, let found), .valueNotFound(_, let found), .keyNotFound(_, let found),
                .dataCorrupted(let found):
                context = found
                let path = context.codingPath.map(\.stringValue).joined(separator: ".")
                raw = "decoding failed\(path.isEmpty ? "" : " at \(path)"): \(context.debugDescription)"
            @unknown default:
                raw = error.localizedDescription
            }
        } else if let error = error as? URLError {
            raw = "\(error.localizedDescription) (URLError \(error.code.rawValue))"
        } else if let localized = error as? any LocalizedError,
            let description = localized.errorDescription,
            !description.isEmpty
        {
            raw = description
        } else {
            let nsError = error as NSError
            raw = "\(nsError.domain) error \(nsError.code)"
        }
        return sanitize(scrubEmbeddedURLs(in: raw))
    }

    private static func scrubEmbeddedURLs(in text: String) -> String {
        let scalars = text.unicodeScalars
        var result = String.UnicodeScalarView()
        result.reserveCapacity(min(scalars.count, maxSanitizedScalars + 1))
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex, result.count <= maxSanitizedScalars {
            let remainingBudget = (maxSanitizedScalars + 1) - result.count
            guard
                let scheme = nextURLScheme(
                    in: scalars,
                    from: cursor,
                    maxPrefixScalars: remainingBudget
                )
            else {
                let tailPrefix = scalars[cursor...].prefix(remainingBudget)
                result.append(contentsOf: tailPrefix)
                break
            }
            result.append(contentsOf: scalars[cursor..<scheme.lowerBound])
            if result.count > maxSanitizedScalars {
                break
            }
            var urlEnd = scheme.upperBound
            var openBrackets = 0
            var closeBrackets = 0
            var inQueryOrFragment = false
            var seenPathSlash = false
            var inUserinfoPassword = false
            var seenAuthorityColon = false
            var prevScalar: Unicode.Scalar?
            while urlEnd < scalars.endIndex {
                let scalar = scalars[urlEnd]
                if scalar.properties.isWhitespace || Self.hardURLDelimiters.contains(scalar) {
                    break
                }
                if urlEnd > scheme.upperBound,
                    !inQueryOrFragment,
                    seenPathSlash || (!inUserinfoPassword && (prevScalar == "," || prevScalar == ";")),
                    prevScalar.map({ !isSchemeScalar($0.value) }) ?? true,
                    let innerSchemeEnd = matchesURLScheme(in: scalars, at: urlEnd),
                    !hasAtInPathBeforeNextSchemeOrQuery(in: scalars, from: innerSchemeEnd)
                {
                    break
                }
                if scalar == "?" || scalar == "#" {
                    inQueryOrFragment = true
                } else if !inQueryOrFragment {
                    if scalar == "/" {
                        if !inUserinfoPassword {
                            seenPathSlash = true
                            seenAuthorityColon = false
                        }
                    } else if !seenPathSlash {
                        if scalar == "@" {
                            inUserinfoPassword = false
                            seenAuthorityColon = false
                        } else if scalar == ":", openBrackets == closeBrackets {
                            seenAuthorityColon = true
                        } else if seenAuthorityColon,
                            !inUserinfoPassword,
                            !(scalar.value >= 0x30 && scalar.value <= 0x39)
                        {
                            if scalar == "," || scalar == ";" {
                                let after = scalars.index(after: urlEnd)
                                if after >= scalars.endIndex
                                    || matchesURLScheme(in: scalars, at: after) == nil
                                {
                                    inUserinfoPassword = true
                                }
                            } else {
                                inUserinfoPassword = true
                            }
                        }
                    }
                }
                if scalar == "[" {
                    openBrackets += 1
                } else if scalar == "]" {
                    closeBrackets += 1
                }
                prevScalar = scalar
                urlEnd = scalars.index(after: urlEnd)
            }
            var candidateEnd = urlEnd
            var candidateOpenBrackets = openBrackets
            var candidateCloseBrackets = closeBrackets
            while candidateEnd > scheme.upperBound {
                let prev = scalars.index(before: candidateEnd)
                let prevScalar = scalars[prev]
                guard Self.trailingURLPunctuation.contains(prevScalar) else { break }
                if prevScalar == "]" {
                    guard candidateCloseBrackets > candidateOpenBrackets else { break }
                    candidateCloseBrackets -= 1
                } else if prevScalar == "[" {
                    candidateOpenBrackets -= 1
                }
                candidateEnd = prev
            }
            if containsEmbeddedSchemeBeforeQueryOrFragment(
                in: scalars,
                range: scheme.upperBound..<candidateEnd
            ) {
                result.append(contentsOf: "(redacted URL)".unicodeScalars)
            } else {
                let rawCandidate = String(scalars[scheme.lowerBound..<candidateEnd])
                if let parsed = URL(string: rawCandidate, encodingInvalidCharacters: false) {
                    result.append(contentsOf: loggable(parsed).unicodeScalars)
                } else {
                    result.append(contentsOf: "(redacted URL)".unicodeScalars)
                }
            }
            result.append(contentsOf: scalars[candidateEnd..<urlEnd])
            cursor = urlEnd
        }
        return String(result)
    }

    private static func isSchemeStart(_ code: UInt32) -> Bool {
        (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A)
    }

    private static func isSchemeScalar(_ code: UInt32) -> Bool {
        isSchemeStart(code)
            || (code >= 0x30 && code <= 0x39)
            || code == 0x2B
            || code == 0x2D
            || code == 0x2E
    }

    private static func hasSchemeSlashes(
        in scalars: String.UnicodeScalarView,
        at colonIndex: String.Index
    ) -> String.Index? {
        guard colonIndex < scalars.endIndex, scalars[colonIndex].value == 0x3A else { return nil }
        let slash1 = scalars.index(after: colonIndex)
        guard slash1 < scalars.endIndex, scalars[slash1].value == 0x2F else { return nil }
        let slash2 = scalars.index(after: slash1)
        guard slash2 < scalars.endIndex, scalars[slash2].value == 0x2F else { return nil }
        return scalars.index(after: slash2)
    }

    private static func nextURLScheme(
        in scalars: String.UnicodeScalarView,
        from start: String.Index,
        maxPrefixScalars: Int
    ) -> Range<String.Index>? {
        var index = start
        var scanned = 0
        var firstAlphaInRun: String.Index?
        while index < scalars.endIndex, scanned < maxPrefixScalars {
            if let afterSlashes = hasSchemeSlashes(in: scalars, at: index),
                let schemeStart = firstAlphaInRun
            {
                return schemeStart..<afterSlashes
            }
            let code = scalars[index].value
            if isSchemeScalar(code) {
                if firstAlphaInRun == nil, isSchemeStart(code) {
                    firstAlphaInRun = index
                }
            } else {
                firstAlphaInRun = nil
            }
            index = scalars.index(after: index)
            scanned += 1
        }
        return nil
    }

    private static func matchesURLScheme(
        in scalars: String.UnicodeScalarView,
        at start: String.Index
    ) -> String.Index? {
        guard start < scalars.endIndex, isSchemeStart(scalars[start].value) else { return nil }
        var idx = scalars.index(after: start)
        while idx < scalars.endIndex, isSchemeScalar(scalars[idx].value) {
            idx = scalars.index(after: idx)
        }
        return hasSchemeSlashes(in: scalars, at: idx)
    }

    private static func hasAtInPathBeforeNextSchemeOrQuery(
        in scalars: String.UnicodeScalarView,
        from afterScheme: String.Index
    ) -> Bool {
        var idx = afterScheme
        var seenSlash = false
        while idx < scalars.endIndex {
            let scalar = scalars[idx]
            if scalar.properties.isWhitespace
                || Self.hardURLDelimiters.contains(scalar)
                || scalar == "?"
                || scalar == "#"
            {
                break
            }
            if hasSchemeSlashes(in: scalars, at: idx) != nil {
                break
            }
            if scalar == "/" {
                seenSlash = true
            } else if seenSlash, scalar == "@" {
                return true
            }
            idx = scalars.index(after: idx)
        }
        return false
    }

    private static func containsEmbeddedSchemeBeforeQueryOrFragment(
        in scalars: String.UnicodeScalarView,
        range: Range<String.Index>
    ) -> Bool {
        var idx = range.lowerBound
        while idx < range.upperBound {
            let scalar = scalars[idx]
            if scalar == "?" || scalar == "#" {
                return false
            }
            if hasSchemeSlashes(in: scalars, at: idx) != nil {
                return true
            }
            idx = scalars.index(after: idx)
        }
        return false
    }

    private static let trailingURLPunctuation: Set<UnicodeScalar> = [".", ",", ";", ")", "]", "'", "\""]
    private static let hardURLDelimiters: Set<UnicodeScalar> = ["\"", "<", ">", "{", "}", "|", "\\", "`"]
    private static let forbiddenLogScalars = CharacterSet.controlCharacters.union(.newlines)
    private static let maxSanitizedScalars = 512

    private static func isForbiddenLogScalar(_ scalar: UnicodeScalar) -> Bool {
        if forbiddenLogScalars.contains(scalar) { return true }
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069:
            return true
        default:
            return false
        }
    }

    /// Replaces newlines, control characters, and bidi overrides with spaces, and
    /// caps length so error summaries cannot inject forged log lines or flood logs.
    package static func sanitize(_ string: String, maxLength: Int = maxSanitizedScalars) -> String {
        let cap = max(0, maxLength)
        var result = String.UnicodeScalarView()
        result.reserveCapacity(min(string.unicodeScalars.count, cap))
        var count = 0
        for scalar in string.unicodeScalars {
            guard count < cap else {
                result.append("\u{2026}")
                break
            }
            if isForbiddenLogScalar(scalar) {
                result.append(" ")
            } else {
                result.append(scalar)
            }
            count += 1
        }
        return String(result)
    }
}
