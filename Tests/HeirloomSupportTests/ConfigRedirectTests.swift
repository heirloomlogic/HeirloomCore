import Foundation
import Testing
@testable import HeirloomSupport
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("Remote config redirects")
struct ConfigRedirectTests {
    @Test(
        "Redirects cannot downgrade HTTPS or escape local HTTP",
        arguments: [
            ("https://example.test/config", "https://cdn.example.test/config", true),
            ("https://example.test/config", "https:///config", false),
            ("https://example.test/config", "http://example.test/config", false),
            ("https://example.test/config", "http://localhost/config", false),
            ("https://example.test/config", "file:///tmp/config", false),
            ("http://localhost/config", "http://127.0.0.1/config", true),
            ("http://localhost/config", "http://[::1]:8080/config", true),
            ("http://[::1]/config", "http://127.0.0.1/config", true),
            ("http://localhost/config", "https://example.test/config", true),
            ("http://localhost/config", "http://example.test/config", false),
            ("http://example.test/config", "http://127.0.0.1/config", false),
            ("http://example.test/config", "http://localhost/config", false),
            ("http://example.test/config", "http://[::1]/config", false),
        ])
    func redirectPolicy(source: String, destination: String, allowed: Bool) async throws {
        let sourceURL = try #require(URL(string: source))
        let target = URLRequest(url: try #require(URL(string: destination)))
        let response = try #require(
            HTTPURLResponse(
                url: sourceURL, statusCode: 302, httpVersion: nil, headerFields: nil))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: sourceURL)
        let decision: URLRequest? = await withCheckedContinuation { continuation in
            SecureConfigRedirects().urlSession(
                session, task: task, willPerformHTTPRedirection: response, newRequest: target
            ) { continuation.resume(returning: $0) }
        }
        #expect((decision != nil) == allowed)
    }

    @Test("Cross-origin redirects strip sensitive headers while same-origin redirects preserve them")
    func headerStrippingAcrossOrigins() async throws {
        let headers = [
            "aUtHoRiZaTiOn": "Bearer secret",
            "Proxy-Authorization": "Basic abc",
            "cOoKiE": "sid=xyz",
            "Accept": "application/json",
            "If-None-Match": "\"v1\"",
        ]
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        func redirectRequest(from source: String, to destination: String) async throws -> URLRequest? {
            let sourceURL = try #require(URL(string: source))
            var target = URLRequest(url: try #require(URL(string: destination)))
            target.allHTTPHeaderFields = headers
            let response = try #require(
                HTTPURLResponse(url: sourceURL, statusCode: 302, httpVersion: nil, headerFields: nil)
            )
            let task = session.dataTask(with: sourceURL)
            return await withCheckedContinuation { continuation in
                SecureConfigRedirects().urlSession(
                    session, task: task, willPerformHTTPRedirection: response, newRequest: target
                ) { continuation.resume(returning: $0) }
            }
        }

        // Cross-host and cross-port strip Authorization, Proxy-Authorization, and Cookie.
        for (src, dst) in [
            ("https://config.example.test/v1", "https://cdn.example.test/v1"),
            ("https://config.example.test/v1", "https://config.example.test:8443/v1"),
        ] {
            let strippedRequest = try #require(await redirectRequest(from: src, to: dst))
            let stripped = try #require(strippedRequest.allHTTPHeaderFields)
            #expect(strippedRequest.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(strippedRequest.value(forHTTPHeaderField: "Proxy-Authorization") == nil)
            #expect(strippedRequest.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(
                stripped.keys.contains(where: { $0.caseInsensitiveCompare("authorization") == .orderedSame }) == false)
            #expect(
                stripped.keys.contains(where: { $0.caseInsensitiveCompare("proxy-authorization") == .orderedSame })
                    == false
            )
            #expect(stripped.keys.contains(where: { $0.caseInsensitiveCompare("cookie") == .orderedSame }) == false)
            #expect(strippedRequest.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect(strippedRequest.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        }

        // Same origin (including implicit/explicit default port 443) preserves headers.
        let sameOrigin = try #require(
            await redirectRequest(from: "https://config.example.test/v1", to: "https://config.example.test:443/v2")
        )
        #expect(sameOrigin.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(sameOrigin.value(forHTTPHeaderField: "Proxy-Authorization") == "Basic abc")
        #expect(sameOrigin.value(forHTTPHeaderField: "Cookie") == "sid=xyz")
        #expect(sameOrigin.value(forHTTPHeaderField: "Accept") == "application/json")

        // Redirects carrying embedded credentials (including non-UTF-8 percent escapes) are rejected outright.
        for credentialed in [
            "https://user:pass@config.example.test/v1",
            "https://user@config.example.test/v1",
            "https://apple.com%FF@config.example.test/v1",
            "https://%FF@config.example.test/v1",
            "https://user:pass%FF@config.example.test/v1",
            "https://:pass%FF@config.example.test/v1",
            "https://@config.example.test/v1",
        ] {
            let denied = try await redirectRequest(from: "https://config.example.test/v1", to: credentialed)
            #expect(denied == nil)
        }
    }
}
