//
//  FetchFailureLogTests.swift
//  HeirloomSupportTests
//
//  What the remote-config channels log when a fetch fails, and when they
//  stay quiet.
//

import Foundation
import Testing
@testable import HeirloomSupport
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("FetchFailureLog")
struct FetchFailureLogTests {
    private let endpoint = URL(static: "https://config.example.test/counter/killswitch")

    @Test("the first failure is logged with the channel, the endpoint, and the error")
    func firstFailureIsLogged() throws {
        let log = FetchFailureLog(channel: "Killswitch", category: "test")

        let line = try #require(log.failed(URLError(.notConnectedToInternet), endpoint: endpoint))

        #expect(line.contains("Killswitch"))
        #expect(line.contains("https://config.example.test/counter/killswitch"))
        #expect(line.contains("URLError \(URLError.Code.notConnectedToInternet.rawValue)"))
        #expect(log.lastLogged == line)
    }

    @Test("a failure identical to the last one logged is not logged again")
    func repeatedFailureIsSuppressed() {
        let log = FetchFailureLog(channel: "Killswitch", category: "test")
        let first = log.failed(URLError(.timedOut), endpoint: endpoint)

        #expect(log.failed(URLError(.timedOut), endpoint: endpoint) == nil)
        #expect(log.lastLogged == first)
    }

    @Test("a different failure is logged")
    func differentFailureIsLogged() {
        let log = FetchFailureLog(channel: "Killswitch", category: "test")
        _ = log.failed(URLError(.timedOut), endpoint: endpoint)

        let second = log.failed(URLError(.cannotFindHost), endpoint: endpoint)

        #expect(second != nil)
        #expect(log.lastLogged == second)
    }

    @Test("after a success, the same failure is logged again")
    func successResetsTheRepeatCheck() {
        let log = FetchFailureLog(channel: "Killswitch", category: "test")
        _ = log.failed(URLError(.timedOut), endpoint: endpoint)

        log.succeeded()

        #expect(log.lastLogged == nil)
        #expect(log.failed(URLError(.timedOut), endpoint: endpoint) != nil)
    }

    @Test(
        "a cancelled fetch is not a failure worth logging",
        arguments: [CancellationError() as any Error, URLError(.cancelled)]
    )
    func cancellationIsNotLogged(error: any Error) {
        let log = FetchFailureLog(channel: "Killswitch", category: "test")
        let earlier = log.failed(URLError(.timedOut), endpoint: endpoint)

        #expect(log.failed(error, endpoint: endpoint) == nil)
        #expect(log.lastLogged == earlier)
    }

    @Test("the endpoint is logged without its query, fragment, or credentials")
    func endpointIsRedacted() throws {
        let log = FetchFailureLog(channel: "Feature flags", category: "test")
        let secretive = URL(static: "https://user:hunter2@config.example.test/app/flags?token=s3cret#frag")

        let line = try #require(log.failed(URLError(.timedOut), endpoint: secretive))

        #expect(line.contains("https://config.example.test/app/flags"))
        for secret in ["user", "hunter2", "token", "s3cret", "frag"] {
            #expect(!line.contains(secret), "leaked \(secret) into \(line)")
        }
    }

    @Test("a service without a known endpoint still logs the error")
    func missingEndpoint() throws {
        let log = FetchFailureLog(channel: "Feature flags", category: "test")

        let line = try #require(log.failed(URLError(.timedOut), endpoint: nil))

        #expect(line.hasPrefix("Feature flags fetch failed:"))
    }

    @Test("a decoding failure names the key path and the reason")
    func decodingFailureIsSummarized() throws {
        struct Wire: Decodable { let flags: [String: Int] }
        let decodingError = try #require(
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(Wire.self, from: Data(#"{"flags":{"a":"x"}}"#.utf8))
            }
        )
        let log = FetchFailureLog(channel: "Feature flags", category: "test")

        let line = try #require(log.failed(decodingError, endpoint: endpoint))

        #expect(line.contains("flags.a"))
        #expect(!line.contains("\"x\""))
    }

    @Test("NSError logs domain and code without dumping userInfo secrets")
    func nsErrorRedactsUserInfo() throws {
        let secretURL = URL(static: "https://user:s3cret@config.example.test/app/flags?token=tok#frag")
        let error = NSError(
            domain: "com.example.network",
            code: 503,
            userInfo: [
                NSURLErrorFailingURLErrorKey: secretURL,
                NSLocalizedDescriptionKey: "secret detail\ninjected",
            ]
        )
        let log = FetchFailureLog(channel: "Feature flags", category: "test")

        let line = try #require(log.failed(error, endpoint: endpoint))

        #expect(line.contains("com.example.network error 503"))
        for leaked in ["user", "s3cret", "token", "tok", "frag", "secret detail", "injected", "\n", "\r"] {
            #expect(!line.contains(leaked), "leaked \(leaked) into \(line)")
        }
    }

    @Test("custom Swift errors do not expose associated payloads")
    func customErrorOmitsAssociatedValues() throws {
        enum SecretError: Error {
            case bad(token: String)
        }
        let log = FetchFailureLog(channel: "Killswitch", category: "test")

        let line = try #require(log.failed(SecretError.bad(token: "hunter2"), endpoint: endpoint))

        #expect(!line.contains("hunter2"))
        #expect(line.contains("error"))
    }

    @Test("newlines and control characters in summaries are sanitized to keep logs single-line")
    func controlCharactersAreSanitized() throws {
        struct InjectedKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        let key = try #require(InjectedKey(stringValue: "flag\r\n[FAKE] line"))
        let error = DecodingError.keyNotFound(
            key,
            DecodingError.Context(
                codingPath: [key],
                debugDescription: "missing\nline\r\t\u{001B}[31m\u{0000}end"
            )
        )
        let summary = FetchFailureLog.summary(of: error)

        for forbidden in ["\r", "\n", "\t", "\u{001B}", "\u{0000}"] {
            #expect(!summary.contains(forbidden))
        }
        #expect(summary.contains("flag"))
        #expect(summary.contains("missing"))
    }

    @Test("embedded URLs inside error debug descriptions are scrubbed of credentials, query, and fragment")
    func embeddedURLsInsideErrorSummariesAreScrubbed() {
        let context = DecodingError.Context(
            codingPath: [],
            debugDescription:
                "redirected to https://user:s3cret@config.example.test/flags?token=tok#frag and http://localhost:8080/health?k=1"
        )
        let summary = FetchFailureLog.summary(of: DecodingError.dataCorrupted(context))

        for leaked in ["user", "s3cret", "token", "tok", "frag", "k=1"] {
            #expect(!summary.contains(leaked), "leaked \(leaked) into \(summary)")
        }
        #expect(summary.contains("https://config.example.test/flags"))
        #expect(summary.contains("http://localhost:8080/health"))
    }

    @Test("sanitize strips bidi override controls and caps long inputs with an ellipsis")
    func sanitizeStripsBidiControlsAndCapsLength() {
        let injected = "ok\u{061C}a\u{200E}b\u{200F}c\u{2028}d\u{2029}e\u{202A}f\u{202E}g\u{2066}h\u{2069}done"
        let clean = FetchFailureLog.sanitize(injected)
        for bidi: UnicodeScalar in [
            "\u{061C}", "\u{200E}", "\u{200F}", "\u{2028}", "\u{2029}", "\u{202A}", "\u{202E}", "\u{2066}", "\u{2069}",
        ] {
            #expect(!clean.unicodeScalars.contains(bidi))
        }
        #expect(clean == "ok a b c d e f g h done")

        let overlong = String(repeating: "x", count: 600)
        let capped = FetchFailureLog.sanitize(overlong)
        #expect(capped.unicodeScalars.count == 513)
        #expect(capped.hasSuffix("\u{2026}"))
        #expect(String(capped.dropLast()) == String(repeating: "x", count: 512))
    }

    @Test("embedded URL scrubbing stays linear on 64 KB payloads, preserves IPv6, and strips multi-URL secrets")
    func embeddedURLScrubbingHandlesLargePayloadsAndNonWhitespaceDelimiters() {
        let cases = [
            "https://ok.test/a,https://user:s3cret@host.test/b?token=tok",
            #"["https://ok.test/a","https://user:s3cret@host.test/b?token=tok"]"#,
            #"https://ok.test/a"https://user:s3cret@host.test/b"#,
        ]
        for raw in cases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["user", "s3cret", "token", "tok"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
            #expect(summary.contains("https://ok.test/a"))
            #expect(summary.contains("https://host.test/b"))
        }

        let ipv6WithPort = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "failed at http://[::1]:8080/flags?token=s3cret"
                )
            )
        )
        #expect(ipv6WithPort.contains("http://[::1]:8080/flags"))
        #expect(!ipv6WithPort.contains("s3cret"))

        let ipv6Bare = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "failed at http://[::1]")
            )
        )
        #expect(ipv6Bare.contains("http://[::1]"))

        let hugePayload = String(repeating: "http://a ", count: 8_000)
        let clock = ContinuousClock()
        let start = clock.now
        let hugeSummary = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: hugePayload))
        )
        #expect(clock.now - start < .seconds(15))
        #expect(hugeSummary.unicodeScalars.count <= 513)

        // Nested URLs inside query parameters or fragments must NOT split and leak secrets.
        let redirectCases = [
            (
                raw:
                    "failed at https://auth.example.test/login?redirect=https://app.example.test/cb&token=s3cret_tok",
                expected: "https://auth.example.test/login",
                leaks: ["s3cret_tok", "token", "redirect"]
            ),
            (
                raw: "failed at https://auth.example.test/login?origin=https://app.example.test&api_key=HUNTER2",
                expected: "https://auth.example.test/login",
                leaks: ["HUNTER2", "api_key", "origin"]
            ),
            (
                raw:
                    "failed at https://auth.example.test/login#next=https://app.example.test/cb&access_token=JWT_SECRET",
                expected: "https://auth.example.test/login",
                leaks: ["JWT_SECRET", "access_token", "next"]
            ),
        ]
        for entry in redirectCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: entry.raw))
            )
            #expect(summary.contains(entry.expected))
            for secret in entry.leaks {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Userinfo passwords containing scheme-like substrings must not leak.
        let passwordCases = [
            "failed at https://user:http://host.test/s3cret_pw@real.test/p",
            "failed at https://user:p,http://host.test/s3cret_pw@real.test/p",
        ]
        for raw in passwordCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["user", "s3cret_pw"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Comma-delimited list starting with a URL that has a query still strips both URLs' secrets.
        let commaAfterQuery = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "https://ok.test/a?q=1,https://user:s3cret@host.test/b?token=tok"
                )
            )
        )
        #expect(commaAfterQuery.contains("https://ok.test/a"))
        for secret in ["user", "s3cret", "token", "tok"] {
            #expect(!commaAfterQuery.contains(secret), "leaked \(secret) into \(commaAfterQuery)")
        }

        // Adjacent URLs without path slash separated by non-`,`/`;` chars must never leak credentials.
        let slashlessAdjacencyCases = [
            "from=https://ok.test&to=https://user:s3cret@host.test/b",
            "(https://ok.test)(https://user:s3cret@host.test/b)",
            "https://ok.test.https://user:s3cret@host.test/b",
            "https://ok.test-https://user:s3cret@host.test/b",
        ]
        for raw in slashlessAdjacencyCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["user", "s3cret"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Unencoded `/` inside userinfo password or `,` in username must not leak credentials.
        let trickyAuthorityCases = [
            "failed at https://user:a/http://host.test/s3cret_pw@real.test/p",
            "failed at https://user:123/http://host.test/s3cret_pw@real.test/p",
            "failed at https://secret_user,http://host.test/s3cret_pw@real.test/p",
        ]
        for raw in trickyAuthorityCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["user", "secret_user", "s3cret_pw"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Valid `host:port,` comma-separated URLs preserve both diagnostic hosts and strip secrets.
        let hostPortComma = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "https://ok.test:8080,https://user:s3cret@host.test/b?token=tok"
                )
            )
        )
        #expect(hostPortComma.contains("https://ok.test:8080"))
        #expect(hostPortComma.contains("https://host.test/b"))
        for secret in ["user", "s3cret", "token", "tok"] {
            #expect(!hostPortComma.contains(secret), "leaked \(secret) into \(hostPortComma)")
        }

        // Non-HTTP(S) proxy/socket/FTP schemes scrub userinfo and queries too.
        let otherSchemes = [
            "socks5://admin:hunter2@proxy.internal:1080/tunnel?token=tok",
            "wss://user:s3cret@config.example.test/stream?api_key=xyz",
            "ftp://user:s3cret@files.example.test/cfg",
        ]
        for raw in otherSchemes {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["admin", "hunter2", "user", "s3cret", "token", "tok", "api_key", "xyz"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Schemes longer than 32 scalars (including trailing 32 chars without letters) are still scrubbed.
        let longSchemeCases = [
            "app-12345678-1234-5678-9012-123456789012://user:s3cret@host.test/cb?token=tok",
            "https://ok.test/a,app-12345678-1234-5678-9012-123456789012://user:s3cret@host.test/b?api_key=xyz",
        ]
        for raw in longSchemeCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            #expect(summary.contains("app-12345678-1234-5678-9012-123456789012://host.test/"))
            for secret in ["user", "s3cret", "token", "tok", "api_key", "xyz"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Schemes starting within the 512-scalar output horizon (e.g. 490 chars) are still scrubbed,
        // while 100 KB alphanumeric runs beyond the horizon stay bounded in time and never leak secrets.
        let horizonScheme = String(repeating: "a", count: 490) + "://user:s3cret@host.test/path"
        let horizonSummary = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: horizonScheme))
        )
        #expect(!horizonSummary.contains("s3cret"))
        #expect(!horizonSummary.contains("user"))

        let longAlphaClock = ContinuousClock()
        let longAlphaStart = longAlphaClock.now
        let oversizedAlphaURL = String(repeating: "a", count: 100_000) + "://user:s3cret@host.test/path"
        let oversizedSummary = FetchFailureLog.summary(
            of: DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: oversizedAlphaURL)
            )
        )
        #expect(longAlphaClock.now - longAlphaStart < .seconds(15))
        #expect(oversizedSummary.hasSuffix("\u{2026}"))
        let expectedPrefix = "decoding failed: " + String(repeating: "a", count: 512 - "decoding failed: ".count)
        #expect(String(oversizedSummary.dropLast()) == expectedPrefix)
        #expect(!oversizedSummary.contains("s3cret"))

        // Unquoted and single-quoted URLs containing RFC 3986 apostrophes must never leak secrets.
        let singleQuoteSecretCases = [
            "request failed for https://config.example.test/flags?note=o'reilly&token=s3cret_tok",
            "failed at https://user:pa's3cret@config.example.test/flags",
            "'https://config.example.test/flags?note=o'reilly&token=s3cret_tok'",
            "'https://user:pa',s3cret@config.example.test/flags'",
            "'https://config.example.test/flags?filter=in('a','b')&token=s3cret_tok'",
            "'https://config.example.test/flags?filter=(eq(x,'a'))&token=s3cret_tok'",
            "'https://user:pa','s3cret@config.example.test/flags'",
            "'https://auth.example.test/login?redirect='https://app.example.test/cb&token=s3cret_tok'",
            "'https://user:pa'http://host.test/s3cret_pw@real.test/p'",
        ]
        for raw in singleQuoteSecretCases {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            for secret in ["s3cret_tok", "s3cret_pw", "s3cret", "user", "o'reilly"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }

        // Adjacent single-quoted URLs still split cleanly and strip secrets from every entry.
        let singleQuotedLists = [
            "['https://ok.test/a?q=1','https://user:s3cret@host.test/b?token=tok']",
            "'https://ok.test/a'https://user:s3cret@host.test/b'",
            "{'url': 'https://ok.test/a?token=s3cret', 'other': 2}",
        ]
        for raw in singleQuotedLists {
            let summary = FetchFailureLog.summary(
                of: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: raw))
            )
            #expect(summary.contains("https://ok.test/a"))
            for secret in ["user", "s3cret", "token", "tok"] {
                #expect(!summary.contains(secret), "leaked \(secret) into \(summary)")
            }
        }
    }
}
