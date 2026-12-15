//
//  KillswitchVerdictTests.swift
//  KillswitchTests
//
//  Tests for killswitch verdict evaluation.
//

import Foundation
import Testing
@testable import Killswitch
#if canImport(SwiftUI)
import SwiftUI
#endif

@Suite("KillswitchVerdict")
struct KillswitchVerdictTests {
    @Test("allowed when empty config")
    func allowedWhenEmptyConfig() {
        let config = KillswitchConfig()
        let verdict = KillswitchVerdict.evaluate(config, against: "1.0.0")
        #expect(verdict == .allowed)
    }

    @Test("blocked when below minimum")
    func blockedWhenBelowMinimum() {
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let verdict = KillswitchVerdict.evaluate(config, against: "1.5.0")
        #expect(verdict == .blocked(title: nil, message: nil, updateURL: nil))
    }

    @Test("allowed at minimum")
    func allowedAtMinimum() {
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let verdict = KillswitchVerdict.evaluate(config, against: "2.0.0")
        #expect(verdict == .allowed)
    }

    @Test("blocked in blocklist")
    func blockedInBlocklist() {
        let config = KillswitchConfig(blockedVersions: ["1.3.0", "1.4.0"])
        let verdict = KillswitchVerdict.evaluate(config, against: "1.3.0")
        #expect(verdict == .blocked(title: nil, message: nil, updateURL: nil))
    }

    @Test("allowed when not in blocklist")
    func allowedWhenNotInBlocklist() {
        let config = KillswitchConfig(blockedVersions: ["1.3.0", "1.4.0"])
        let verdict = KillswitchVerdict.evaluate(config, against: "1.5.0")
        #expect(verdict == .allowed)
    }

    @Test("blocked in range")
    func blockedInRange() {
        let config = KillswitchConfig(blockedRanges: ["1.0.0..<2.0.0"])
        let verdict = KillswitchVerdict.evaluate(config, against: "1.5.0")
        #expect(verdict == .blocked(title: nil, message: nil, updateURL: nil))
    }

    @Test("allowed at exclusive upper bound")
    func allowedAtExclusiveUpperBound() {
        let config = KillswitchConfig(blockedRanges: ["1.0.0..<2.0.0"])
        let verdict = KillswitchVerdict.evaluate(config, against: "2.0.0")
        #expect(verdict == .allowed)
    }

    @Test("unparseable version -> allowed (fail-open)")
    func unparseableVersionAllowed() {
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let verdict = KillswitchVerdict.evaluate(config, against: "not-a-version")
        #expect(verdict == .allowed)
    }

    @Test("two-component marketing version below minimum is blocked")
    func marketingVersionBelowMinimumBlocked() {
        // CFBundleShortVersionString may carry 1–3 components; "1.5" must
        // evaluate (as 1.5.0) instead of failing open and going inert.
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let verdict = KillswitchVerdict.evaluate(config, against: "1.5")
        #expect(verdict == .blocked(title: nil, message: nil, updateURL: nil))
    }

    @Test("two-component marketing version at minimum is allowed")
    func marketingVersionAtMinimumAllowed() {
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")
        let verdict = KillswitchVerdict.evaluate(config, against: "2.0")
        #expect(verdict == .allowed)
    }

    @Test(
        "openableUpdateURL honours only safe schemes with a non-empty host",
        arguments: [
            ("https://example.com/update", true),
            ("HTTPS://example.com/update", true),
            ("itms-apps://apps.apple.com/app/id1", true),
            ("ITMS-APPS://apps.apple.com/app/id1", true),
            ("macappstore://apps.apple.com/app/id1", true),
            ("MACAPPSTORE://apps.apple.com/app/id1", true),
            ("https://", false),
            ("itms-apps://", false),
            ("macappstore://", false),
            ("https:///path", false),
            ("http://example.com/update", false),
            ("ftp://example.com/update", false),
            ("someapp://deeplink", false),
        ]
    )
    func openableUpdateURLSchemes(urlString: String, openable: Bool) {
        let verdict = KillswitchVerdict.blocked(
            title: nil, message: nil, updateURL: URL(string: urlString)
        )
        #expect((verdict.openableUpdateURL != nil) == openable)
        if !openable {
            #expect(verdict.defaultPlatformOpenableUpdateURL == nil)
        }
    }

    @Test(
        "openableUpdateURL rejects embedded userinfo including invalid-UTF-8 percent escapes",
        arguments: [
            "https://apple.com%FF@evil.com/update",
            "itms-apps://apps.apple.com%FF@evil.com/id1",
            "macappstore://apps.apple.com%FF@evil.com/id1",
            "https://%FF@evil.com/update",
            "https://user:pass%FF@evil.com/update",
            "https://:pass%FF@evil.com/update",
            "https://@evil.com/update",
        ]
    )
    func openableUpdateURLRejectsPercentEncodedUserinfo(urlString: String) throws {
        let url = try #require(URL(string: urlString))
        let verdict = KillswitchVerdict.blocked(title: nil, message: nil, updateURL: url)
        #expect(verdict.openableUpdateURL == nil)
        #expect(verdict.defaultPlatformOpenableUpdateURL == nil)
    }

    @Test("uses config title and message when blocked")
    func usesConfigTitleAndMessage() {
        let config = KillswitchConfig(
            minimumSupportedVersion: "2.0.0",
            blockedTitle: "Update Required",
            blockedMessage: "Please update to continue.",
            updateURL: "https://example.com/update"
        )
        let verdict = KillswitchVerdict.evaluate(config, against: "1.0.0")
        #expect(
            verdict
                == .blocked(
                    title: "Update Required",
                    message: "Please update to continue.",
                    updateURL: URL(static: "https://example.com/update")
                )
        )
    }

    // MARK: - Malformed rules

    @Test(
        "a config-side rule that fails strict parsing is reported, not skipped silently",
        arguments: [
            (KillswitchConfig(minimumSupportedVersion: "2.0"), #"minimumSupportedVersion "2.0""#),
            (KillswitchConfig(minimumSupportedVersion: "v2.0.0"), #"minimumSupportedVersion "v2.0.0""#),
            (KillswitchConfig(minimumSupportedVersion: " 2.0.0"), #"minimumSupportedVersion " 2.0.0""#),
            (KillswitchConfig(blockedVersions: ["0.9.0", "1.4"]), #"blockedVersions "1.4""#),
            (KillswitchConfig(blockedRanges: ["1.4.0 ..< 1.5.0"]), #"blockedRanges "1.4.0 ..< 1.5.0""#),
            (KillswitchConfig(blockedRanges: ["1.5.0..<1.4.0"]), #"blockedRanges "1.5.0..<1.4.0""#),
        ]
    )
    func malformedRuleIsReported(config: KillswitchConfig, rule: String) {
        // Strict config-side parsing is deliberate, so the rule stays dead and
        // the verdict fails open. What changes is that it is dead *visibly*:
        // `evaluate` logs every entry reported here. An operator who typed
        // "2.0" into the incident lever otherwise sees their JSON served
        // verbatim and believes every client is blocked.
        #expect(KillswitchVerdict.evaluate(config, against: "1.0.0") == .allowed)
        #expect(config.malformedRules == [rule])
    }

    @Test("a well-formed config reports nothing")
    func wellFormedConfigReportsNothing() {
        let config = KillswitchConfig(
            minimumSupportedVersion: "1.2.0",
            blockedVersions: ["1.4.2", "2.0.0-beta.1"],
            blockedRanges: ["1.5.0..<1.5.3"]
        )
        #expect(config.malformedRules.isEmpty)
    }

    @Test("a key this build doesn't declare is ignored, not rejected")
    func ignoresUndeclaredKey() throws {
        let json = """
            { "minimumSupportedVersion": "2.0.0", "blockedBuilds": [42] }
            """
        let config = try JSONDecoder().decode(KillswitchConfig.self, from: Data(json.utf8))
        #expect(config == KillswitchConfig(minimumSupportedVersion: "2.0.0"))
    }

    #if canImport(SwiftUI)
    @Test("killswitchBlocker modifier and KillswitchBlockerView construct cleanly")
    @MainActor
    func blockerViewConstructs() {
        let blocked = KillswitchVerdict.blocked(
            title: "Update Required",
            message: String(repeating: "Long update instructions. ", count: 20),
            updateURL: URL(static: "https://example.com/update")
        )
        _ = Text("App").killswitchBlocker(verdict: blocked, onUpdate: {})
        _ = Text("App").killswitchBlocker(verdict: .allowed, onUpdate: {})
        _ = Text("App").killswitchBlocker(
            verdict: blocked,
            onUpdate: {},
            blocker: { _, _, onUpdate in
                Button("Update") { onUpdate?() }
            }
        )
        _ = KillswitchBlockerView(title: "Update", message: "Please update.", onUpdate: {})
        _ = KillswitchBlockerView(title: "   ", message: "", onUpdate: nil)
    }
    #endif

    @Test("openableUpdateURL rejects URLs containing embedded user credentials")
    func rejectsURLWithCredentials() {
        let withUser = KillswitchVerdict.blocked(
            title: nil,
            message: nil,
            updateURL: URL(string: "https://apple.com@evil.example/update")
        )
        #expect(withUser.openableUpdateURL == nil)

        let withUserAndPass = KillswitchVerdict.blocked(
            title: nil,
            message: nil,
            updateURL: URL(string: "https://user:pass@example.com/update")
        )
        #expect(withUserAndPass.openableUpdateURL == nil)
    }

    @Test("unsupported killswitch config version fails open in evaluate and controller hydration")
    @MainActor
    func unsupportedVersionFailsOpenInEvaluateAndHydrated() {
        let v2 = KillswitchConfig(version: 2, minimumSupportedVersion: "99.0.0")
        #expect(KillswitchVerdict.evaluate(v2, against: "1.0.0") == .allowed)

        let service = KillswitchService(
            fetch: { KillswitchConfig() },
            loadCached: { v2 },
            saveCached: { _ in },
            cacheLifetime: .seconds(60)
        )
        #expect(KillswitchController(service: service, appVersion: { "1.0.0" }).verdict == .unknown)
    }

    #if canImport(SwiftUI)
    @Test("KillswitchBlockerModifier honors canOpenUpdateURL and controller overload compiles")
    @MainActor
    func blockerHonorsCanOpenUpdateURL() {
        let blocked = KillswitchVerdict.blocked(
            title: "Update",
            message: String(repeating: "Long copy. ", count: 20),
            updateURL: URL(static: "https://example.com/update")
        )
        let makeBlocker: @MainActor (String?, String?, (@MainActor () -> Void)?) -> KillswitchBlockerView = {
            title, message, onUpdate in
            KillswitchBlockerView(title: title, message: message, onUpdate: onUpdate)
        }

        let hiddenModifier = KillswitchBlockerModifier(
            verdict: blocked,
            canOpenUpdateURL: false,
            onUpdate: {},
            blocker: makeBlocker
        )
        #expect(hiddenModifier.effectiveOnUpdate == nil)

        let shownModifier = KillswitchBlockerModifier(
            verdict: blocked,
            canOpenUpdateURL: true,
            onUpdate: {},
            blocker: makeBlocker
        )
        #expect(shownModifier.effectiveOnUpdate != nil)

        let inferredAllowed = KillswitchBlockerModifier(
            verdict: blocked,
            canOpenUpdateURL: nil,
            onUpdate: {},
            blocker: makeBlocker
        )
        #expect(inferredAllowed.effectiveOnUpdate != nil)

        let unsafeURLBlocked = KillswitchVerdict.blocked(
            title: "Update",
            message: nil,
            updateURL: URL(string: "javascript:alert(1)")
        )
        let inferredRejected = KillswitchBlockerModifier(
            verdict: unsafeURLBlocked,
            canOpenUpdateURL: nil,
            onUpdate: {},
            blocker: makeBlocker
        )
        #expect(inferredRejected.effectiveOnUpdate == nil)

        let missingURLBlocked = KillswitchVerdict.blocked(
            title: "Update",
            message: nil,
            updateURL: nil
        )
        let inferredMissing = KillswitchBlockerModifier(
            verdict: missingURLBlocked,
            canOpenUpdateURL: nil,
            onUpdate: {},
            blocker: makeBlocker
        )
        #expect(inferredMissing.effectiveOnUpdate == nil)

        _ = Text("App").modifier(shownModifier)
    }
    #endif

    @Test("malformed rule logging sanitizes control sequences and handles large rule lists")
    func malformedRulesSanitizationAndCap() {
        let noisyVersions = (0..<12).map { "bad\n\($0)\u{202E}value" }
        let config = KillswitchConfig(blockedVersions: noisyVersions)
        #expect(KillswitchVerdict.evaluate(config, against: "1.0.0") == .allowed)

        let sanitized = KillswitchVerdict.sanitizeDiagnostic("bad\n\r\t\u{202E}x")
        #expect(!sanitized.contains("\n"))
        #expect(!sanitized.contains("\u{202E}"))
        #expect(sanitized.contains(#"\n"#))
    }

    @Test("defaultPlatformOpenableUpdateURL enforces platform opener schemes")
    func defaultPlatformURLFiltering() {
        let httpsBlocked = KillswitchVerdict.blocked(
            title: nil, message: nil, updateURL: URL(string: "https://example.com/update")
        )
        let itmsBlocked = KillswitchVerdict.blocked(
            title: nil, message: nil, updateURL: URL(string: "itms-apps://apps.apple.com/app/id1")
        )
        #if os(watchOS)
        #expect(httpsBlocked.defaultPlatformOpenableUpdateURL == nil)
        #expect(itmsBlocked.defaultPlatformOpenableUpdateURL == nil)
        #elseif os(tvOS)
        #expect(httpsBlocked.defaultPlatformOpenableUpdateURL == nil)
        #expect(itmsBlocked.defaultPlatformOpenableUpdateURL != nil)
        #else
        #expect(httpsBlocked.defaultPlatformOpenableUpdateURL != nil)
        #expect(itmsBlocked.defaultPlatformOpenableUpdateURL != nil)
        #endif
    }
}
