//
//  HTTPFeatureFlagsServiceTests.swift
//  FeatureFlagsTests
//

import Foundation
import Synchronization
import Testing
@testable import FeatureFlags
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("HTTPFeatureFlagsService", .serialized)
struct HTTPFeatureFlagsServiceTests {
    @Test("decodes a valid JSON response")
    func decodesValidResponse() async throws {
        let json = """
            { "version": 1, "flags": { "f": { "type": "boolean", "rollout": 50 } } }
            """
        let url = URL(static: "https://example.test/flags.json")
        let session = StubURLSession.with(data: Data(json.utf8), response: .ok(url: url))
        defer { session.invalidateAndCancel() }

        let service = HTTPFeatureFlagsService(url: url, session: session)
        let config = try await service.fetch()

        #expect(config.version == 1)
        #expect(config.flags.count == 1)
    }

    @Test("throws on non-2xx response without decoding the body")
    func throwsOnHTTPError() async {
        let url = URL(static: "https://example.test/flags.json")
        // A perfectly decodable body: if the status guard were skipped this
        // would decode cleanly, so a throw proves the body is never read.
        let body = Data(#"{ "version": 1, "flags": {} }"#.utf8)
        let session = StubURLSession.with(data: body, response: .status(500, url: url))
        defer { session.invalidateAndCancel() }
        let service = HTTPFeatureFlagsService(url: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .badServerResponse)
    }

    @Test("throws when the body exceeds the 1 MB cap")
    func throwsOnOversizedBody() async {
        let url = URL(static: "https://example.test/flags.json")
        let oversized = Data(repeating: 0x7B, count: 1_000_001)
        let session = StubURLSession.with(data: oversized, response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = HTTPFeatureFlagsService(url: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .dataLengthExceedsMaximum)
    }

    @Test("rejects early on an oversized declared Content-Length")
    func rejectsOversizedContentLength() async {
        let url = URL(static: "https://example.test/flags.json")
        // Tiny body, but the response claims a payload far above the cap.
        let session = StubURLSession.with(
            data: Data("{}".utf8),
            response: .status(200, url: url, headers: ["Content-Length": "5000000"])
        )
        defer { session.invalidateAndCancel() }
        let service = HTTPFeatureFlagsService(url: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .dataLengthExceedsMaximum)
    }

    @Test("throws on malformed JSON")
    func throwsOnMalformedJSON() async {
        let url = URL(static: "https://example.test/flags.json")
        let session = StubURLSession.with(data: Data("not json".utf8), response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = HTTPFeatureFlagsService(url: url, session: session)

        await #expect(throws: (any Error).self) {
            _ = try await service.fetch()
        }
    }

    @Test("applies the fetch timeout to the request")
    func appliesFetchTimeout() async throws {
        let url = URL(static: "https://example.test/flags.json")
        let session = StubURLSession.with(
            data: Data(#"{ "version": 1, "flags": {} }"#.utf8),
            response: .ok(url: url)
        )
        defer { session.invalidateAndCancel() }
        let service = HTTPFeatureFlagsService(url: url, fetchTimeout: .seconds(5), session: session)
        #expect(service.fetchTimeout == .seconds(5))

        _ = try await service.fetch()

        #expect(URLProtocolStub.lastRequest?.timeoutInterval == 5)
        #expect(service.cacheScope == HTTPFeatureFlagsService.endpointDigest(for: url))
    }

    @Test("endpoint allowance is case-insensitive and permits IPv6 loopback")
    func endpointAllowance() {
        #expect(HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "HTTPS://Example.Test/flags.json")))
        #expect(HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "HTTP://LOCALHOST:8080/flags.json")))
        #expect(HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "http://127.0.0.1:8080/flags.json")))
        #expect(HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "http://[::1]:8080/flags.json")))
        #expect(!HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "http://example.test/flags.json")))
        #expect(!HTTPFeatureFlagsService.isAllowedEndpoint(URL(static: "ftp://localhost/flags.json")))

        _ = HTTPFeatureFlagsService(url: URL(static: "HTTPS://example.test/flags.json"))
        _ = HTTPFeatureFlagsService(url: URL(static: "HTTP://[::1]:8080/flags.json"))
    }
}

// MARK: - URLSession stub helpers

private enum StubURLSession {
    static func with(data: Data, response: HTTPURLResponse) -> URLSession {
        URLProtocolStub.setResponse(data: data, response: response)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolStub.self]
        return URLSession(configuration: config)
    }
}

extension HTTPURLResponse {
    fileprivate static func ok(url: URL) -> HTTPURLResponse {
        status(200, url: url)
    }
    fileprivate static func status(
        _ code: Int, url: URL, headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        guard
            let response = HTTPURLResponse(
                url: url,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )
        else {
            preconditionFailure("HTTPURLResponse(\(code)) construction failed for \(url)")
        }
        return response
    }
}

private final class URLProtocolStub: URLProtocol {
    private struct StubState: @unchecked Sendable {
        var payload: (data: Data, response: HTTPURLResponse)?
        var lastRequest: URLRequest?
    }

    private static let state = Mutex(StubState())

    /// The most recent request the stub served, for request-shape assertions.
    static var lastRequest: URLRequest? {
        state.withLock { $0.lastRequest }
    }

    static func setResponse(data: Data, response: HTTPURLResponse) {
        state.withLock { $0.payload = (data, response) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        state.withLock { $0.lastRequest = request }
        return true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let (data, response) = URLProtocolStub.state.withLock({ $0.payload }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
