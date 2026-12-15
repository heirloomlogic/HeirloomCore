//
//  BoundedResponse.swift
//  HeirloomSupport
//
//  One capped, streamed response reader for the remote-config channels.
//

package import Foundation
#if canImport(FoundationNetworking)
package import FoundationNetworking
#endif
#if !canImport(Darwin)
import Synchronization
#endif

private let remoteConfigLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "remoteconfig")

/// Fetches a response body while enforcing a byte cap and deadline during the transfer.
package enum BoundedResponse {
    /// Ephemeral `URLSession` with no disk cache, cookie storage, or credential
    /// storage, so remote-config fetches never write request URLs or set cookies
    /// into shared system caches.
    package static let ephemeralSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// Returns `true` when `endpoint` uses `https` with a non-empty host, or
    /// `http` targeting a loopback host (`localhost`, `127.0.0.1`, `::1`).
    package static func isAllowedEndpoint(_ endpoint: URL) -> Bool {
        guard let scheme = endpoint.scheme?.lowercased(),
            let host = endpoint.host()?.lowercased(),
            !host.isEmpty
        else { return false }
        if scheme == "https" {
            return true
        }
        guard scheme == "http" else { return false }
        return SecureConfigRedirects.loopbackHosts.contains(host)
    }

    /// Emits a `fault` log in Release builds when a remote-config channel is
    /// configured with a loopback `http` endpoint.
    package static func warnIfLoopbackInRelease(_ endpoint: URL, channel: String) {
        #if !DEBUG
        if endpoint.scheme?.lowercased() == "http" {
            let loggable = FetchFailureLog.loggable(endpoint)
            remoteConfigLogger.fault(
                "\(channel) configured with loopback HTTP endpoint \(loggable) in a Release build."
            )
        }
        #endif
    }

    /// Fetches `request`, refusing anything larger than `limit` or slower than
    /// `deadline`.
    package static func data(
        for request: URLRequest,
        session: URLSession,
        limit: Int,
        deadline: Duration? = nil
    ) async throws -> Data {
        guard let deadline else {
            return try await transfer(request, session: session, limit: limit)
        }
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await transfer(request, session: session, limit: limit) }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let data = try await group.next() else { throw URLError(.timedOut) }
            return data
        }
    }

    /// The deadline for a `fetchTimeout` given in seconds, or `nil` when the
    /// value can't be one.
    package static func deadline(forTimeout seconds: TimeInterval) -> Duration? {
        let century: TimeInterval = 100 * 365 * 24 * 3600
        guard seconds.isFinite, seconds > 0, seconds <= century else { return nil }
        return .seconds(seconds)
    }

    /// The warning for a 2xx response marked `X-Config-Source: default`, or
    /// `nil` for any other.
    package static func unseededDefaultWarning(for response: HTTPURLResponse) -> String? {
        let source = response.value(forHTTPHeaderField: "X-Config-Source")
        guard source?.trimmingCharacters(in: .whitespaces).lowercased() == "default" else { return nil }
        let endpoint = response.url.map(FetchFailureLog.loggable) ?? "The config endpoint"
        return """
            \(endpoint) served its unseeded default (X-Config-Source: default). \
            Check the app ID in the URL, or seed the key.
            """
    }

    private static func transfer(
        _ request: URLRequest,
        session: URLSession,
        limit: Int
    ) async throws -> Data {
        guard limit >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request, delegate: SecureConfigRedirects())
        var reachedEOF = false
        defer {
            if !reachedEOF {
                bytes.task.cancel()
            }
        }
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            throw URLError(
                .badServerResponse,
                userInfo: [NSLocalizedDescriptionKey: "The server answered HTTP \(http.statusCode)."]
            )
        }
        #if DEBUG
        if let warning = unseededDefaultWarning(for: http) {
            remoteConfigLogger.warning(warning)
        }
        #endif
        if response.expectedContentLength > Int64(limit) {
            throw URLError(.dataLengthExceedsMaximum)
        }

        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Int(min(response.expectedContentLength, Int64(limit))))
        }
        let chunkSize = min(65_536, max(limit, 1))
        var chunk = [UInt8]()
        chunk.reserveCapacity(chunkSize)
        for try await byte in bytes {
            guard data.count + chunk.count < limit else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            chunk.append(byte)
            if chunk.count == chunkSize {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        data.append(contentsOf: chunk)
        reachedEOF = true
        return data
        #else
        let delegate = BoundedDataDelegate(limit: limit)
        let streamingSession = URLSession(
            configuration: session.configuration,
            delegate: delegate,
            delegateQueue: nil
        )
        defer { streamingSession.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = streamingSession.dataTask(with: request)
                if delegate.attach(task: task, continuation: continuation) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
        }
        #endif
    }
}

#if !canImport(Darwin)
private final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TransferState {
        var data = Data()
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<Data, any Error>?
        var isCancelled = false
        var isFinished = false
    }

    private let limit: Int
    private let redirects = SecureConfigRedirects()
    private let state = Mutex(TransferState())

    init(limit: Int) {
        self.limit = limit
    }

    func attach(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<Data, any Error>
    ) -> Bool {
        let shouldResume = state.withLock { state in
            if state.isCancelled || state.isFinished {
                return false
            }
            state.task = task
            state.continuation = continuation
            return true
        }
        if !shouldResume {
            task.cancel()
            continuation.resume(throwing: CancellationError())
        }
        return shouldResume
    }

    func cancel() {
        let pending: (task: URLSessionDataTask?, continuation: CheckedContinuation<Data, any Error>?) =
            state.withLock { state in
                state.isCancelled = true
                guard !state.isFinished else { return (nil, nil) }
                state.isFinished = true
                let continuation = state.continuation
                state.continuation = nil
                let task = state.task
                state.task = nil
                return (task, continuation)
            }
        pending.task?.cancel()
        pending.continuation?.resume(throwing: CancellationError())
    }

    private func fail(with error: any Error) {
        let pending: (task: URLSessionDataTask?, continuation: CheckedContinuation<Data, any Error>?) =
            state.withLock { state in
                guard !state.isFinished else { return (nil, nil) }
                state.isFinished = true
                let continuation = state.continuation
                state.continuation = nil
                let task = state.task
                state.task = nil
                return (task, continuation)
            }
        pending.task?.cancel()
        pending.continuation?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        redirects.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            fail(with: URLError(.badServerResponse))
            return
        }
        guard (200...299).contains(http.statusCode) else {
            completionHandler(.cancel)
            fail(
                with: URLError(
                    .badServerResponse,
                    userInfo: [NSLocalizedDescriptionKey: "The server answered HTTP \(http.statusCode)."]
                )
            )
            return
        }
        #if DEBUG
        if let warning = BoundedResponse.unseededDefaultWarning(for: http) {
            remoteConfigLogger.warning(warning)
        }
        #endif
        if response.expectedContentLength > Int64(limit) {
            completionHandler(.cancel)
            fail(with: URLError(.dataLengthExceedsMaximum))
            return
        }
        if response.expectedContentLength > 0 {
            let reserve = Int(min(response.expectedContentLength, Int64(limit)))
            state.withLock { $0.data.reserveCapacity(reserve) }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = state.withLock { state -> Bool in
            guard !state.isFinished else { return false }
            if state.data.count + data.count > limit {
                return true
            }
            state.data.append(data)
            return false
        }
        if exceeded {
            fail(with: URLError(.dataLengthExceedsMaximum))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let outcome: (continuation: CheckedContinuation<Data, any Error>?, result: Result<Data, any Error>) =
            state.withLock { state in
                guard !state.isFinished else { return (nil, .success(Data())) }
                state.isFinished = true
                let continuation = state.continuation
                state.continuation = nil
                state.task = nil
                if let error {
                    return (continuation, .failure(error))
                }
                return (continuation, .success(state.data))
            }
        outcome.continuation?.resume(with: outcome.result)
    }
}
#endif

/// HTTPS requests cannot acquire an insecure hop through a redirect, even when
/// the host app permits insecure loads. Local HTTP stays local for development.
/// Embedded credentials are rejected, and sensitive headers are stripped when
/// crossing origins.
final class SecureConfigRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
    private static let sensitiveHeaders: Set<String> = ["authorization", "proxy-authorization", "cookie"]

    private static func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    private static func isSameOrigin(_ source: URL?, _ destination: URL) -> Bool {
        guard let source,
            let sourceScheme = source.scheme?.lowercased(),
            let destScheme = destination.scheme?.lowercased(),
            let sourceHost = source.host()?.lowercased(),
            let destHost = destination.host()?.lowercased()
        else {
            return false
        }
        return sourceScheme == destScheme
            && sourceHost == destHost
            && effectivePort(for: source) == effectivePort(for: destination)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url,
            let host = url.host()?.lowercased(),
            !host.isEmpty,
            url.user == nil,
            url.password == nil,
            url.user(percentEncoded: true) == nil,
            url.password(percentEncoded: true) == nil,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
            components.user == nil,
            components.password == nil,
            components.percentEncodedUser == nil,
            components.percentEncodedPassword == nil
        else {
            return completionHandler(nil)
        }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let sourceHost = response.url?.host()?.lowercased() ?? ""
        let isLocalHTTP =
            response.url?.scheme?.lowercased() == "http"
            && Self.loopbackHosts.contains(sourceHost)
            && url.scheme?.lowercased() == "http"
            && Self.loopbackHosts.contains(host)
        guard isHTTPS || isLocalHTTP else {
            return completionHandler(nil)
        }
        if Self.isSameOrigin(response.url, url) {
            completionHandler(request)
        } else {
            var sanitized = request
            if let keys = sanitized.allHTTPHeaderFields?.keys {
                for key in keys where Self.sensitiveHeaders.contains(key.lowercased()) {
                    sanitized.setValue(nil, forHTTPHeaderField: key)
                }
            }
            for header in ["Authorization", "Proxy-Authorization", "Cookie"] {
                sanitized.setValue(nil, forHTTPHeaderField: header)
            }
            completionHandler(sanitized)
        }
    }
}
