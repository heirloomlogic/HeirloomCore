//
//  SemanticVersion.swift
//  Killswitch
//
//  SemVer parser with full precedence comparison.
//

import Foundation

/// A parsed semantic version conforming to the SemVer 2.0.0 spec.
public struct SemanticVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// Major version number.
    public let major: Int
    /// Minor version number.
    public let minor: Int
    /// Patch version number.
    public let patch: Int
    /// Prerelease identifiers; empty for stable releases.
    public let prerelease: [PrereleaseIdentifier]

    /// Canonical SemVer string representation (for example `"1.2.3"` or
    /// `"1.2.3-beta.1"`).
    public var description: String {
        let core = "\(major).\(minor).\(patch)"
        guard !prerelease.isEmpty else { return core }
        return "\(core)-\(prerelease.map(\.description).joined(separator: "."))"
    }

    /// Creates a version from its components.
    public init(
        major: Int,
        minor: Int,
        patch: Int,
        prerelease: [PrereleaseIdentifier] = []
    ) {
        precondition(
            major >= 0 && minor >= 0 && patch >= 0,
            "SemanticVersion components must be non-negative"
        )
        for identifier in prerelease {
            switch identifier {
            case .numeric(let value):
                precondition(value >= 0, "SemanticVersion numeric prerelease identifier must be non-negative")
            case .alphanumeric(let text):
                let bytes = text.utf8
                precondition(
                    !bytes.isEmpty && bytes.allSatisfy(Self.isIdentifierByte)
                        && !bytes.allSatisfy(Self.isASCIIDigit),
                    "SemanticVersion alphanumeric prerelease identifier must be non-empty ASCII [0-9A-Za-z-] containing at least one non-digit"
                )
            }
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    /// Parses a SemVer string such as `"1.2.3"`, `"1.2.3-beta.1"`,
    /// or `"1.2.3-beta.1+build42"`. Returns `nil` on malformed input,
    /// including version cores with fewer than three components.
    public init?(_ string: String) {
        self.init(string, padPartialCore: false)
    }

    /// Leniently parses a locally-sourced version such as
    /// `CFBundleShortVersionString`, which Apple permits to have one to four
    /// numeric components.
    public init?(tolerant string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(trimmed, padPartialCore: true)
    }

    private init?(_ string: String, padPartialCore: Bool) {
        guard !string.isEmpty else { return nil }

        let versionString: Substring
        if let plusIndex = string.firstIndex(of: "+") {
            versionString = string[..<plusIndex]
            let buildString = string[string.index(after: plusIndex)...]
            guard Self.isValidBuildMetadata(buildString) else { return nil }
        } else {
            versionString = string[...]
        }

        let coreAndPrerelease = versionString.split(
            separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard !coreAndPrerelease.isEmpty else { return nil }
        let coreString = coreAndPrerelease[0]

        var parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        if padPartialCore {
            if (1...2).contains(parts.count) {
                parts.append(contentsOf: repeatElement("0", count: 3 - parts.count))
            } else if parts.count == 4,
                !parts[3].utf8.isEmpty,
                parts[3].utf8.allSatisfy(Self.isASCIIDigit)
            {
                parts = Array(parts.prefix(3))
            }
        }
        guard parts.count == 3,
            let major = Self.parseCoreComponent(parts[0], allowLeadingZeros: padPartialCore),
            let minor = Self.parseCoreComponent(parts[1], allowLeadingZeros: padPartialCore),
            let patch = Self.parseCoreComponent(parts[2], allowLeadingZeros: padPartialCore)
        else { return nil }

        self.major = major
        self.minor = minor
        self.patch = patch

        if coreAndPrerelease.count == 2 {
            guard let parsed = Self.parsePrerelease(coreAndPrerelease[1]) else { return nil }
            self.prerelease = parsed
        } else {
            self.prerelease = []
        }
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        isASCIIDigit(byte)
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || byte == UInt8(ascii: "-")
    }

    private static func parseCoreComponent(_ part: Substring, allowLeadingZeros: Bool) -> Int? {
        let bytes = part.utf8
        guard !bytes.isEmpty, bytes.allSatisfy(isASCIIDigit) else { return nil }
        if !allowLeadingZeros, bytes.count > 1, bytes.first == UInt8(ascii: "0") {
            return nil
        }
        return Int(part)
    }

    private static func parsePrerelease(_ prereleaseString: Substring) -> [PrereleaseIdentifier]? {
        let identifiers = prereleaseString.split(separator: ".", omittingEmptySubsequences: false)
        guard !identifiers.isEmpty else { return nil }

        var parsed: [PrereleaseIdentifier] = []
        parsed.reserveCapacity(identifiers.count)
        for id in identifiers {
            let bytes = id.utf8
            guard !bytes.isEmpty, bytes.allSatisfy(isIdentifierByte) else { return nil }
            if bytes.allSatisfy(isASCIIDigit) {
                if bytes.count > 1, bytes.first == UInt8(ascii: "0") {
                    return nil
                }
                guard let numeric = Int(id) else { return nil }
                parsed.append(.numeric(numeric))
            } else {
                parsed.append(.alphanumeric(String(id)))
            }
        }
        return parsed
    }

    private static func isValidBuildMetadata(_ buildString: Substring) -> Bool {
        let identifiers = buildString.split(separator: ".", omittingEmptySubsequences: false)
        guard !identifiers.isEmpty else { return false }
        return identifiers.allSatisfy { id in
            let bytes = id.utf8
            return !bytes.isEmpty && bytes.allSatisfy(isIdentifierByte)
        }
    }

    /// SemVer 2.0.0 precedence comparison.
    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true): return false
        case (true, false): return false
        case (false, true): return true
        case (false, false): break
        }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for i in 0..<count where lhs.prerelease[i] != rhs.prerelease[i] {
            return lhs.prerelease[i] < rhs.prerelease[i]
        }

        return lhs.prerelease.count < rhs.prerelease.count
    }

    /// A single prerelease identifier, either numeric or alphanumeric.
    public enum PrereleaseIdentifier: Sendable, Hashable, Comparable, CustomStringConvertible {
        /// Numeric prerelease identifier (e.g. `1` in `-beta.1`).
        case numeric(Int)
        /// Alphanumeric prerelease identifier (e.g. `beta` in `-beta.1`).
        case alphanumeric(String)

        /// String form of this prerelease identifier.
        public var description: String {
            switch self {
            case .numeric(let value): String(value)
            case .alphanumeric(let value): value
            }
        }

        /// Numeric identifiers sort before alphanumeric; within a kind, natural ordering.
        public static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
            switch (lhs, rhs) {
            case (.numeric(let l), .numeric(let r)):
                return l < r
            case (.numeric, .alphanumeric):
                return true
            case (.alphanumeric, .numeric):
                return false
            case (.alphanumeric(let l), .alphanumeric(let r)):
                return l < r
            }
        }
    }
}
