//
//  ConsoleAnalyticsServiceTests.swift
//  AnalyticsTests
//

import Foundation
import Testing

@testable import Analytics

@Suite("ConsoleAnalyticsService")
struct ConsoleAnalyticsServiceTests {
    @Test("formats scalar values")
    func formatsScalars() {
        #expect(consoleAnalyticsDescription(.string("pro")) == "pro")
        #expect(consoleAnalyticsDescription(.int(5)) == "5")
        #expect(consoleAnalyticsDescription(.bool(true)) == "true")
        #expect(consoleAnalyticsDescription(.bool(false)) == "false")
        #expect(consoleAnalyticsDescription(.null) == "null")
    }

    @Test("formats a date as ISO-8601")
    func formatsDate() {
        let date = Date(timeIntervalSince1970: 0)
        #expect(consoleAnalyticsDescription(.date(date)) == "1970-01-01T00:00:00Z")
    }

    @Test("formats nested arrays and dicts with sorted keys")
    func formatsNested() {
        let value: AnalyticsValue = .dict([
            "b": .int(2),
            "a": .array([.string("x"), .bool(false)]),
        ])
        #expect(consoleAnalyticsDescription(value) == "{a: [x, false], b: 2}")
    }

    @Test("formats a property bag with sorted keys")
    func formatsPropertyBag() {
        let props: [String: AnalyticsValue] = ["tier": "pro", "amount": 5]
        #expect(consoleAnalyticsPropertiesDescription(props) == "amount=5, tier=pro")
        #expect(consoleAnalyticsPropertiesDescription([:]) == "{}")
    }

    @Test("every protocol method runs without crashing")
    func smokeAllMethods() async {
        let service = ConsoleAnalyticsService()
        await service.track(AnalyticsEvent("opened", ["count": 1]))
        await service.identify(userID: "u1", properties: ["tier": "pro"])
        await service.alias(newID: "u1", previousID: "anon")
        await service.reset()
        await service.flush()
    }

    @Test("sanitizeConsoleText preserves grapheme clusters and never slices multi-character escapes")
    func sanitizeConsoleTextPreservesGraphemesAndEscapes() {
        let family74 = String(repeating: "👨‍👩‍👧‍👦", count: 74)
        let sanitized74 = sanitizeConsoleText(family74)
        #expect(sanitized74 == family74)
        #expect(sanitized74.count == 74)

        let family513 = String(repeating: "👨‍👩‍👧‍👦", count: 513)
        let sanitized513 = sanitizeConsoleText(family513)
        #expect(sanitized513 == String(repeating: "👨‍👩‍👧‍👦", count: 511) + "\u{2026}")
        #expect(sanitized513.count == 512)

        let combining512 = String(repeating: "a", count: 510) + "e\u{0301}x"
        let sanitizedCombining = sanitizeConsoleText(combining512)
        #expect(sanitizedCombining == combining512)
        #expect(sanitizedCombining.count == 512)

        let escapeBoundary = String(repeating: "a", count: 510) + "\nb"
        let sanitizedEscape = sanitizeConsoleText(escapeBoundary)
        #expect(sanitizedEscape == String(repeating: "a", count: 510) + "\u{2026}")
        #expect(!sanitizedEscape.hasSuffix("\\\u{2026}"))
    }

    @Test("sanitizeConsoleText escapes bidi controls and caps per-grapheme combining scalars")
    func sanitizeConsoleTextEscapesBidiAndCapsCombiningScalars() {
        let bidi = "user\u{202E}txt\u{2066}hidden\u{2069}\u{061C}\u{200E}\u{200F}"
        let sanitizedBidi = sanitizeConsoleText(bidi)
        #expect(sanitizedBidi == "user txt hidden    ")

        let zalgo = "a" + String(repeating: "\u{0301}", count: 50_000) + "b"
        let sanitizedZalgo = sanitizeConsoleText(zalgo)
        #expect(sanitizedZalgo.count == 2)
        #expect(sanitizedZalgo.unicodeScalars.count == 33)
    }

    @Test("sanitizeConsoleText preserves clean printable ASCII on fast path and caps depth/items")
    func consoleCapsDepthItemsAndAsciiFastPath() async {
        let ascii = "Screen_View-123:/profile?tab=overview"
        #expect(sanitizeConsoleText(ascii) == ascii)

        // Nesting past maxConsoleNestingDepth (8) truncates to "<max-depth>".
        var nested: AnalyticsValue = .string("leaf")
        for _ in 0..<10 {
            nested = .array([nested])
        }
        let renderedNested = consoleAnalyticsDescription(nested)
        #expect(renderedNested.contains("<max-depth>"))
        #expect(!renderedNested.contains("leaf"))

        // Collection items past 32 emit a remainder summary.
        let largeArray = AnalyticsValue.array((0..<40).map { .int($0) })
        let renderedArray = consoleAnalyticsDescription(largeArray)
        #expect(renderedArray.contains("\u{2026}(+8 more)"))

        var largeBag: [String: AnalyticsValue] = [:]
        for idx in 0..<35 {
            largeBag["k\(String(format: "%02d", idx))"] = .int(idx)
        }
        let renderedBag = consoleAnalyticsPropertiesDescription(largeBag)
        #expect(renderedBag.contains("\u{2026}(+3 more)"))

        // Deep nesting checks non-finite doubles iteratively without overflowing the stack.
        var deepFinite: AnalyticsValue = .double(1.5)
        var deepNaN: AnalyticsValue = .double(.nan)
        for _ in 0..<250 {
            deepFinite = .array([deepFinite])
            deepNaN = .dict(["next": deepNaN])
        }
        let console = ConsoleAnalyticsService()
        await console.track(AnalyticsEvent("deep_finite", ["v": deepFinite]))
        await console.track(AnalyticsEvent("deep_nan", ["v": deepNaN]))
    }

    @Test("console description and non-finite scan survive 32^8 copy-on-write trees and UTF-8 byte cap")
    func exponentialCoWTreeAndByteCap() async {
        var cowNode: AnalyticsValue = .double(.nan)
        for _ in 0..<8 {
            cowNode = .array(Array(repeating: cowNode, count: 32))
        }
        let clock = ContinuousClock()
        let start = clock.now
        let rendered = consoleAnalyticsDescription(cowNode)
        var props: [String: AnalyticsValue] = [:]
        for idx in 0..<8 {
            props["k\(idx)"] = cowNode
        }
        let console = ConsoleAnalyticsService()
        await console.track(AnalyticsEvent("cow_bomb", props))
        let elapsed = clock.now - start

        #expect(elapsed < .seconds(15))
        #expect(rendered.count <= 5_000)
        #expect(rendered.contains("<truncated>") || rendered.contains("<max-depth>") || rendered.contains("nan"))

        // High-byte scalar cluster is capped cleanly under maxConsoleUTF8Bytes (16,384).
        let tallCluster = "a" + String(repeating: "\u{0301}", count: 31)
        let bombText = String(repeating: tallCluster, count: 400)
        let sanitizedBomb = sanitizeConsoleText(bombText)
        #expect(sanitizedBomb.utf8.count <= 16_384)
        #expect(sanitizedBomb.hasSuffix("\u{2026}"))
    }
}
