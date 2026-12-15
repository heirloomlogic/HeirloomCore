//
//  SemanticVersionTests.swift
//  KillswitchTests
//
//  Tests for SemanticVersion parsing and comparison.
//

import Testing

@testable import Killswitch

@Suite("SemanticVersion")
struct SemanticVersionTests {
    @Test("parses major.minor.patch")
    func parseMajorMinorPatch() {
        let v = SemanticVersion("3.8.0")
        #expect(v != nil)
        #expect(v?.major == 3)
        #expect(v?.minor == 8)
        #expect(v?.patch == 0)
        #expect(v?.prerelease.isEmpty == true)
    }

    @Test("parses prerelease")
    func parsePrerelease() {
        let v = SemanticVersion("4.0.0-beta.1")
        #expect(v != nil)
        #expect(v?.major == 4)
        #expect(v?.minor == 0)
        #expect(v?.patch == 0)
        #expect(
            v?.prerelease == [
                .alphanumeric("beta"),
                .numeric(1),
            ]
        )
    }

    @Test("rejects malformed", arguments: ["", "1", "1.2", "a.b.c", "1.2.3.4", "1.2.3."])
    func rejectsMalformed(input: String) {
        #expect(SemanticVersion(input) == nil)
    }

    @Test(
        "tolerant parse pads partial versions",
        arguments: [("2", 2, 0, 0), ("2.1", 2, 1, 0), ("2.1.5", 2, 1, 5)]
    )
    func tolerantPadsPartialVersions(input: String, major: Int, minor: Int, patch: Int) {
        let v = SemanticVersion(tolerant: input)
        #expect(v?.major == major)
        #expect(v?.minor == minor)
        #expect(v?.patch == patch)
    }

    @Test("tolerant parse handles prerelease on a partial core")
    func tolerantHandlesPrerelease() {
        let v = SemanticVersion(tolerant: "2.1-beta.1")
        #expect(v == SemanticVersion(major: 2, minor: 1, patch: 0, prerelease: [.alphanumeric("beta"), .numeric(1)]))
    }

    @Test(
        "tolerant parse still rejects malformed",
        arguments: ["", "a.b", "1.", "1..2", "1.2.3.4.5", "1.2.3.beta"]
    )
    func tolerantRejectsMalformed(input: String) {
        #expect(SemanticVersion(tolerant: input) == nil)
    }

    @Test("tolerant parse drops a valid 4th build component while strict parse rejects 4 parts")
    func tolerantFourComponentAppleVersion() {
        #expect(SemanticVersion("2.1.0.4") == nil)
        #expect(SemanticVersion(tolerant: "2.1.0.4") == SemanticVersion(major: 2, minor: 1, patch: 0))
        #expect(
            SemanticVersion(tolerant: "2.1.0.4-beta.1")
                == SemanticVersion(major: 2, minor: 1, patch: 0, prerelease: [.alphanumeric("beta"), .numeric(1)])
        )
    }

    @Test("CustomStringConvertible formats SemanticVersion and VersionRange canonically")
    func stringDescriptions() throws {
        #expect(String(describing: SemanticVersion(major: 1, minor: 2, patch: 3)) == "1.2.3")
        #expect(
            String(
                describing: SemanticVersion(
                    major: 1, minor: 2, patch: 3, prerelease: [.alphanumeric("rc"), .numeric(2)]
                )
            ) == "1.2.3-rc.2"
        )
        let range = try #require(VersionRange("1.0.0..<2.0.0-beta.1"))
        #expect(String(describing: range) == "1.0.0..<2.0.0-beta.1")
    }

    @Test("strips build metadata")
    func stripsBuildMetadata() {
        let v = SemanticVersion("1.2.3+sha.abc")
        #expect(v != nil)
        #expect(v?.major == 1)
        #expect(v?.minor == 2)
        #expect(v?.patch == 3)
        #expect(v?.prerelease.isEmpty == true)
    }

    @Test("ordering by patch")
    func orderingByPatch() {
        let a = SemanticVersion("1.0.0")!
        let b = SemanticVersion("1.0.1")!
        #expect(a < b)
    }

    @Test("ordering by minor")
    func orderingByMinor() {
        let a = SemanticVersion("1.0.9")!
        let b = SemanticVersion("1.1.0")!
        #expect(a < b)
    }

    @Test("ordering by major")
    func orderingByMajor() {
        let a = SemanticVersion("1.9.9")!
        let b = SemanticVersion("2.0.0")!
        #expect(a < b)
    }

    @Test("stable outranks prerelease")
    func stableOutranksPrerelease() {
        let pre = SemanticVersion("1.0.0-beta.1")!
        let stable = SemanticVersion("1.0.0")!
        #expect(pre < stable)
    }

    @Test("equality ignores build metadata")
    func equalityIgnoresBuildMetadata() {
        let a = SemanticVersion("1.2.3")!
        let b = SemanticVersion("1.2.3+sha.abc")!
        #expect(a == b)
    }

    @Test(
        "strict parser rejects leading zeros, signs, empty prerelease segments, and invalid characters",
        arguments: [
            "-1.2.3",
            "+1.2.3",
            "1.+2.3",
            "1.2.+3",
            "01.2.3",
            "1.02.3",
            "1.2.03",
            "00.0.0",
            "1.2.3-",
            "1.2.3-alpha..1",
            "1.2.3-.alpha",
            "1.2.3-alpha.",
            "1.2.3-01",
            "1.2.3-alpha!",
            "1.2.3-α",
            "1.2.3-99999999999999999999999999",
            "1.2.3+",
            "1.2.3+!@#",
            "1.2.3+a..b",
            "1.2.3+.a",
            "1.2.3+a.",
            "1.2.3+a+b",
            "١.2.3",
            "1\u{0301}.2.3",
        ]
    )
    func strictRejectsInvalidSemVer2(input: String) {
        #expect(SemanticVersion(input) == nil)
    }

    @Test(
        "tolerant parser rejects signs, non-ASCII digits, and invalid prerelease or build metadata",
        arguments: [
            "+1",
            "+1.2",
            "-1",
            "-1.2",
            "1.+2",
            "١.2",
            "1\u{0301}",
            "1.2-",
            "1.2-alpha..1",
            "1.2-01",
            "1.2+",
            "1.2+a..b",
        ]
    )
    func tolerantRejectsInvalidInputs(input: String) {
        #expect(SemanticVersion(tolerant: input) == nil)
    }

    @Test("prerelease identifier with hyphen is alphanumeric, never negative numeric")
    func prereleaseHyphenIsAlphanumeric() throws {
        let hyphenated = try #require(SemanticVersion("1.0.0--1"))
        let numeric = try #require(SemanticVersion("1.0.0-1"))
        #expect(hyphenated.prerelease == [.alphanumeric("-1")])
        #expect(numeric < hyphenated)
    }

    @Test("valid prerelease and build metadata edge cases")
    func validSemVer2EdgeCases() throws {
        let zeroPre = try #require(SemanticVersion("1.0.0-0"))
        #expect(zeroPre.prerelease == [.numeric(0)])

        let zeroAlpha = try #require(SemanticVersion("1.0.0-0a"))
        #expect(zeroAlpha.prerelease == [.alphanumeric("0a")])

        let buildWithLeadingZeros = try #require(SemanticVersion("1.2.3+001.build-42"))
        #expect(buildWithLeadingZeros == SemanticVersion(major: 1, minor: 2, patch: 3))
    }

    @Test(
        "rejects invalid characters in prerelease identifiers",
        arguments: ["1.0.0-bad_id", "1.0.0-a$b", "1.0.0-rc.1_2"]
    )
    func rejectsInvalidPrereleaseChars(input: String) {
        #expect(SemanticVersion(input) == nil)
        #expect(SemanticVersion(tolerant: input) == nil)
    }

    @Test("tolerant parser trims surrounding whitespace while strict parser rejects it")
    func tolerantTrimsWhitespace() {
        #expect(SemanticVersion(tolerant: "  2.1  ") == SemanticVersion(major: 2, minor: 1, patch: 0))
        #expect(SemanticVersion(tolerant: "\n1.2.3\t") == SemanticVersion(major: 1, minor: 2, patch: 3))
        #expect(SemanticVersion(" 1.2.3 ") == nil)
        #expect(SemanticVersion(tolerant: "   ") == nil)
    }

    @Test("tolerant 4th build component does not overflow Int32 and prerelease/VersionRange edges compare accurately")
    func overflowSafeFourthPartPrereleaseAndVersionRangeEdges() throws {
        // Long numeric 4th component must not trap or fail on 32-bit platforms like watchOS.
        #expect(
            SemanticVersion(tolerant: "2.1.0.9999999999999999999999")
                == SemanticVersion(major: 2, minor: 1, patch: 0)
        )

        // SemVer 2.0.0 prerelease precedence: shorter < longer, numeric < alphanumeric.
        let alpha = try #require(SemanticVersion("1.0.0-alpha"))
        let alpha1 = try #require(SemanticVersion("1.0.0-alpha.1"))
        let alphaBeta = try #require(SemanticVersion("1.0.0-alpha.beta"))
        let beta = try #require(SemanticVersion("1.0.0-beta"))
        let rc1 = try #require(SemanticVersion("1.0.0-rc.1"))
        let release = try #require(SemanticVersion("1.0.0"))
        #expect(alpha < alpha1)
        #expect(alpha1 < alphaBeta)
        #expect(alphaBeta < beta)
        #expect(beta < rc1)
        #expect(rc1 < release)

        // VersionRange boundary & invalid order checks.
        #expect(VersionRange("2.0.0..<2.0.0") == nil)
        #expect(VersionRange("2.0.0..<1.9.9") == nil)
        #expect(VersionRange("1.0.0..<1.0.0-beta.1") == nil)
        let range = try #require(VersionRange("1.0.0-alpha..<1.0.0"))
        #expect(range.contains(alpha))
        #expect(range.contains(rc1))
        #expect(!range.contains(release))
    }
}
