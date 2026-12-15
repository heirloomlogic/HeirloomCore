//
//  KillswitchConfig.swift
//  Killswitch
//
//  Decoded shape of the remote killswitch JSON.
//

import Foundation

/// The remote killswitch configuration fetched from the server.
///
/// Version fields are parsed strictly and must be full `major.minor.patch`
/// SemVer — `"2.0"` is rejected. Only the app's own version is parsed
/// leniently at evaluation time (`SemanticVersion.init(tolerant:)`).
public struct KillswitchConfig: Codable, Sendable, Equatable, Hashable {
    /// Schema version. Currently `1`. Decoding rejects any other version.
    public var version: Int
    /// Versions below this SemVer string are blocked.
    public var minimumSupportedVersion: String?
    /// Exact version strings to block.
    public var blockedVersions: [String]?
    /// Half-open ranges (`"a.b.c..<x.y.z"`) to block.
    public var blockedRanges: [String]?
    /// Override for the blocker's title string.
    public var blockedTitle: String?
    /// Override for the blocker's body copy.
    public var blockedMessage: String?
    /// URL presented as an "Update" action on the blocker.
    public var updateURL: String?

    /// Creates a config; optional rule and copy fields default to `nil` and
    /// `version` defaults to `1`.
    public init(
        version: Int = 1,
        minimumSupportedVersion: String? = nil,
        blockedVersions: [String]? = nil,
        blockedRanges: [String]? = nil,
        blockedTitle: String? = nil,
        blockedMessage: String? = nil,
        updateURL: String? = nil
    ) {
        self.version = version
        self.minimumSupportedVersion = minimumSupportedVersion
        self.blockedVersions = blockedVersions
        self.blockedRanges = blockedRanges
        self.blockedTitle = blockedTitle
        self.blockedMessage = blockedMessage
        self.updateURL = updateURL
    }

    /// Decodes a killswitch config, defaulting an omitted `version` to `1` and
    /// throwing `DecodingError.dataCorrupted` if `version != 1`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard decodedVersion == 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: "unsupported killswitch config version \(decodedVersion)"
            )
        }
        self.version = decodedVersion
        self.minimumSupportedVersion = try container.decodeIfPresent(
            String.self, forKey: .minimumSupportedVersion)
        self.blockedVersions = try container.decodeIfPresent([String].self, forKey: .blockedVersions)
        self.blockedRanges = try container.decodeIfPresent([String].self, forKey: .blockedRanges)
        self.blockedTitle = try container.decodeIfPresent(String.self, forKey: .blockedTitle)
        self.blockedMessage = try container.decodeIfPresent(String.self, forKey: .blockedMessage)
        self.updateURL = try container.decodeIfPresent(String.self, forKey: .updateURL)
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version
        case minimumSupportedVersion
        case blockedVersions
        case blockedRanges
        case blockedTitle
        case blockedMessage
        case updateURL
    }

    static func unknownKeys(in data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        return object.keys.filter { !known.contains($0) }.sorted()
    }

    struct ParsedRules {
        let minimumSupportedVersion: SemanticVersion?
        let blockedVersions: [SemanticVersion]
        let blockedRanges: [VersionRange]
        let malformed: [String]
    }

    func parsedRules() -> ParsedRules {
        var malformed: [String] = []

        var parsedMinimum: SemanticVersion?
        if let minimumSupportedVersion {
            if let version = SemanticVersion(minimumSupportedVersion) {
                parsedMinimum = version
            } else {
                malformed.append(#"minimumSupportedVersion "\#(minimumSupportedVersion)""#)
            }
        }

        var parsedBlockedVersions: [SemanticVersion] = []
        if let blockedVersions {
            parsedBlockedVersions.reserveCapacity(blockedVersions.count)
            for versionString in blockedVersions {
                if let version = SemanticVersion(versionString) {
                    parsedBlockedVersions.append(version)
                } else {
                    malformed.append(#"blockedVersions "\#(versionString)""#)
                }
            }
        }

        var parsedBlockedRanges: [VersionRange] = []
        if let blockedRanges {
            parsedBlockedRanges.reserveCapacity(blockedRanges.count)
            for rangeString in blockedRanges {
                if let range = VersionRange(rangeString) {
                    parsedBlockedRanges.append(range)
                } else {
                    malformed.append(#"blockedRanges "\#(rangeString)""#)
                }
            }
        }

        return ParsedRules(
            minimumSupportedVersion: parsedMinimum,
            blockedVersions: parsedBlockedVersions,
            blockedRanges: parsedBlockedRanges,
            malformed: malformed
        )
    }

    var malformedRules: [String] { parsedRules().malformed }
}
