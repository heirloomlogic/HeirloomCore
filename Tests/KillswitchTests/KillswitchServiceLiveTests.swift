//
//  KillswitchServiceLiveTests.swift
//  KillswitchTests
//

import Dispatch
import Foundation
import Synchronization
import Testing
@testable import Killswitch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("KillswitchService.live", .serialized)
struct KillswitchServiceLiveTests {
    // MARK: - Fetch

    @Test("decodes a valid JSON response")
    func decodesValidResponse() async throws {
        let json = """
            { "minimumSupportedVersion": "2.0.0", "blockedVersions": ["1.9.9"] }
            """
        let url = URL(static: "https://example.test/killswitch.json")
        let session = StubURLSession.with(data: Data(json.utf8), response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)

        let config = try await service.fetch()

        #expect(config.minimumSupportedVersion == "2.0.0")
        #expect(config.blockedVersions == ["1.9.9"])
    }

    @Test("throws on non-2xx response without decoding the body")
    func throwsOnHTTPError() async {
        let url = URL(static: "https://example.test/killswitch.json")
        // A perfectly decodable body: if the status guard were skipped this
        // would decode cleanly, so a throw proves the body is never read.
        let body = Data(#"{ "minimumSupportedVersion": "2.0.0" }"#.utf8)
        let session = StubURLSession.with(data: body, response: .status(500, url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .badServerResponse)
    }

    @Test("throws when the body exceeds the 64 KB cap")
    func throwsOnOversizedBody() async {
        let url = URL(static: "https://example.test/killswitch.json")
        let oversized = Data(repeating: 0x7B, count: 65_537)
        let session = StubURLSession.with(data: oversized, response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .dataLengthExceedsMaximum)

        let defaultService = KillswitchService(
            fetch: { KillswitchConfig() },
            loadCached: { nil },
            saveCached: { _ in }
        )
        #expect(defaultService.cacheLifetime == .seconds(3600))
    }

    @Test("rejects early on an oversized declared Content-Length")
    func rejectsOversizedContentLength() async {
        let url = URL(static: "https://example.test/killswitch.json")
        // Tiny body, but the response claims a payload far above the cap.
        let session = StubURLSession.with(
            data: Data("{}".utf8),
            response: .status(200, url: url, headers: ["Content-Length": "5000000"])
        )
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)

        let error = await #expect(throws: URLError.self) {
            _ = try await service.fetch()
        }
        #expect(error?.code == .dataLengthExceedsMaximum)
    }

    @Test("a non-positive fetchTimeout fetches without a deadline instead of trapping")
    func nonPositiveFetchTimeoutDoesNotTrap() async throws {
        let url = URL(static: "https://example.test/killswitch.json")
        let session = StubURLSession.with(data: Data("{}".utf8), response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, fetchTimeout: .zero, session: session)

        #expect(try await service.fetch() == KillswitchConfig())
    }

    @Test("a trickling response is abandoned at fetchTimeout, not kept alive by each byte")
    func tricklingResponseTimesOut() async throws {
        let url = URL(static: "https://example.test/killswitch.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrickleProtocolStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, fetchTimeout: .milliseconds(500), session: session)

        // `timeoutInterval` is an idle timeout: a byte every 50 ms resets it
        // forever. Only a wall-clock deadline ends this transfer, and it has to,
        // or the plugin never reaches the `catch` that serves the cached block.
        let clock = ContinuousClock()
        let started = clock.now
        let fetch = Task { try await service.fetch() }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(15))
            fetch.cancel()
        }
        let result = await fetch.result
        watchdog.cancel()

        #expect(clock.now - started < .seconds(15), "still in flight until the watchdog cancelled it")
        #expect(throws: URLError(.timedOut)) { try result.get() }
    }

    // MARK: - Cache

    @Test("saveCached / loadCached round-trips a config")
    func cacheRoundTrip() async throws {
        let url = URL(static: "https://example.test/killswitch.json")
        let session = StubURLSession.with(data: Data(), response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)
        defer { Self.removeCacheFile() }

        let config = KillswitchConfig(
            minimumSupportedVersion: "3.1.4",
            blockedVersions: ["3.0.0"],
            blockedTitle: "Update required"
        )
        service.saveCached(config)

        #expect(service.loadCached() == config)
    }

    @Test("a cache written for another endpoint is not read")
    func cacheIsBoundToItsEndpoint() async throws {
        defer { Self.removeCacheFile() }
        let written = URL(static: "https://a.test/killswitch.json")
        let read = URL(static: "https://b.test/killswitch.json")
        let session = StubURLSession.with(data: Data(), response: .ok(url: written))
        defer { session.invalidateAndCancel() }

        KillswitchService.live(endpoint: written, session: session)
            .saveCached(KillswitchConfig(minimumSupportedVersion: "9.9.9"))

        // Same file, different endpoint. The cache is the killswitch's second
        // input path and carries the same authority as the endpoint, so a
        // payload this build didn't ask for has to read as absent — not as a
        // verdict. Fail-open means the tick then goes to the network.
        #expect(KillswitchService.live(endpoint: read, session: session).loadCached() == nil)
        #expect(KillswitchService.live(endpoint: written, session: session).loadCached() != nil)
    }

    @Test("a cache from an unreadable file reads as absent rather than throwing")
    func corruptCacheReadsAsAbsent() async throws {
        defer { Self.removeCacheFile() }
        let url = URL(static: "https://example.test/killswitch.json")
        let session = StubURLSession.with(data: Data(), response: .ok(url: url))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: url, session: session)
        let cacheURL = KillswitchService.cacheFileURL()

        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: cacheURL, options: .atomic)

        #expect(service.loadCached() == nil)
    }

    @Test("the cache is scoped to this bundle, not shared across every Swidux app")
    func cacheIsScopedToTheBundle() {
        let cachesDirectory =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let cacheURL = KillswitchService.cacheFileURL()

        // On a non-sandboxed macOS build `.cachesDirectory` is `~/Library/Caches`,
        // shared by every process in the user account — so an unscoped filename
        // means one Swidux app reads another's blocked verdict.
        #expect(cacheURL.deletingLastPathComponent().standardizedFileURL != cachesDirectory.standardizedFileURL)
        #expect(cacheURL.deletingLastPathComponent().lastPathComponent == KillswitchService.cacheScope)
    }

    @Test("cached file hashes endpoint instead of writing plaintext credentials or tokens")
    func cacheStoresEndpointDigestNotPlaintext() throws {
        defer { Self.removeCacheFile() }
        let endpoint = URL(static: "https://user:secret-pass@example.test/killswitch.json?token=abc123")
        let otherToken = URL(static: "https://user:secret-pass@example.test/killswitch.json?token=other")
        let session = StubURLSession.with(data: Data(), response: .ok(url: endpoint))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: endpoint, session: session)
        let config = KillswitchConfig(minimumSupportedVersion: "2.0.0")

        service.saveCached(config)
        let raw = try String(contentsOf: KillswitchService.cacheFileURL(), encoding: .utf8)

        #expect(!raw.contains("example.test"))
        #expect(!raw.contains("secret-pass"))
        #expect(!raw.contains("abc123"))
        #expect(service.loadCached() == config)
        #expect(KillswitchService.live(endpoint: otherToken, session: session).loadCached() == nil)
    }

    @Test("cacheScope sanitizes empty, traversal, and disallowed characters")
    func cacheScopeSanitization() {
        #expect(KillswitchService.sanitizedCacheScope(for: nil) == "swidux-killswitch")
        #expect(KillswitchService.sanitizedCacheScope(for: "") == "swidux-killswitch")
        #expect(KillswitchService.sanitizedCacheScope(for: ".") == "swidux-killswitch")
        #expect(KillswitchService.sanitizedCacheScope(for: "..") == "swidux-killswitch")
        #expect(KillswitchService.sanitizedCacheScope(for: "../escape/path") == ".._escape_path")
        #expect(KillswitchService.sanitizedCacheScope(for: "com.example.App-1_test") == "com.example.App-1_test")
    }

    @Test("endpoint allowance is case-insensitive and permits IPv6 loopback")
    func allowedEndpoints() {
        #expect(KillswitchService.isAllowedEndpoint(URL(static: "HTTPS://Example.Test/killswitch.json")))
        #expect(KillswitchService.isAllowedEndpoint(URL(static: "HTTP://LOCALHOST:8080/killswitch.json")))
        #expect(KillswitchService.isAllowedEndpoint(URL(static: "http://127.0.0.1:8080/killswitch.json")))
        #expect(KillswitchService.isAllowedEndpoint(URL(static: "http://[::1]:8080/killswitch.json")))
        #expect(!KillswitchService.isAllowedEndpoint(URL(static: "http://example.test/killswitch.json")))
        #expect(!KillswitchService.isAllowedEndpoint(URL(static: "ftp://example.test/killswitch.json")))

        _ = KillswitchService.live(endpoint: URL(static: "HTTP://[::1]:8080/killswitch.json"))
        _ = KillswitchService.live(endpoint: URL(static: "HTTPS://example.test/killswitch.json"))
    }

    @Test("live loadCached hits the in-memory fresh cache even after disk deletion")
    func inMemoryFreshCacheServesWithoutDiskRead() async throws {
        defer { Self.removeCacheFile() }
        let endpoint = URL(static: "https://example.test/killswitch-mem.json")
        let session = StubURLSession.with(data: Data(), response: .ok(url: endpoint))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: endpoint, session: session)
        let config = KillswitchConfig(minimumSupportedVersion: "4.0.0")

        service.saveCached(config)
        Self.removeCacheFile()
        #expect(service.loadCached() == config)
    }

    @Test("live saveCached ignores unsupported config version")
    func liveSaveCachedIgnoresUnsupportedVersion() async throws {
        defer { Self.removeCacheFile() }
        Self.removeCacheFile()
        let endpoint = URL(static: "https://example.test/killswitch-bad-version.json")
        let session = StubURLSession.with(data: Data(), response: .ok(url: endpoint))
        defer { session.invalidateAndCancel() }
        let service = KillswitchService.live(endpoint: endpoint, session: session)

        service.saveCached(KillswitchConfig(version: 2, minimumSupportedVersion: "9.9.9"))
        #expect(service.loadCached() == nil)
    }

    @Test("live exposes cacheLifetime before fetchTimeout matching init and mock")
    func liveParameterOrderMatchesInitAndMock() {
        let endpoint = URL(static: "https://example.test/killswitch-params.json")
        let service = KillswitchService.live(
            endpoint: endpoint,
            cacheLifetime: .seconds(120),
            fetchTimeout: .seconds(5)
        )
        #expect(service.cacheLifetime == .seconds(120))
        #expect(service.fetchTimeout == .seconds(5))
    }

    /// Removes the whole scoped cache directory so a round-trip test leaves no
    /// residue for other tests or runs.
    private static func removeCacheFile() {
        try? FileManager.default.removeItem(
            at: KillswitchService.cacheFileURL().deletingLastPathComponent())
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
    private struct StubPayload: @unchecked Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    private static let payload = Mutex<StubPayload?>(nil)

    static func setResponse(data: Data, response: HTTPURLResponse) {
        payload.withLock { $0 = StubPayload(data: data, response: response) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let installed = URLProtocolStub.payload.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: installed.response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: installed.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Answers 200, then sends one byte every 50 ms until the loader stops it —
/// a response that never goes idle long enough for `timeoutInterval` to fire.
private final class WeakTrickleStubRef: @unchecked Sendable {
    weak var value: TrickleProtocolStub?
    init(_ value: TrickleProtocolStub) { self.value = value }
}

private final class TrickleProtocolStub: URLProtocol {
    private static let queueKey = DispatchSpecificKey<UUID>()
    private let queueID = UUID()
    private let queue: DispatchQueue
    private var stopped = false
    private var timer: DispatchSourceTimer?

    #if os(Linux)
    required override init(
        request: URLRequest,
        cachedResponse: CachedURLResponse?,
        client: (any URLProtocolClient)?
    ) {
        let queue = DispatchQueue(label: "KillswitchTests.TrickleProtocolStub")
        queue.setSpecific(key: Self.queueKey, value: queueID)
        self.queue = queue
        super.init(request: request, cachedResponse: cachedResponse, client: client)
    }
    #else
    override init(
        request: URLRequest,
        cachedResponse: CachedURLResponse?,
        client: (any URLProtocolClient)?
    ) {
        let queue = DispatchQueue(label: "KillswitchTests.TrickleProtocolStub")
        queue.setSpecific(key: Self.queueKey, value: queueID)
        self.queue = queue
        super.init(request: request, cachedResponse: cachedResponse, client: client)
    }
    #endif

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        queue.sync {
            guard !stopped, let url = request.url else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse.ok(url: url), cacheStoragePolicy: .notAllowed)
            guard !stopped else { return }
            let weakRef = WeakTrickleStubRef(self)
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            source.setEventHandler {
                weakRef.value?.deliverChunk()
            }
            timer = source
            source.resume()
        }
    }
    override func stopLoading() {
        let tearDown = {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) == queueID {
            tearDown()
        } else {
            queue.sync(execute: tearDown)
        }
    }

    private func deliverChunk() {
        guard !stopped else { return }
        client?.urlProtocol(self, didLoad: Data(" ".utf8))
    }
}
