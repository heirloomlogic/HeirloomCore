//
//  AnalyticsTestServices.swift
//  AnalyticsTests
//
//  Test helpers built on the public RecordingAnalyticsService.
//

@testable import Analytics

extension RecordingAnalyticsService {
    /// ``calls`` as short labels (`"track"`, `"consent(true)"`), for
    /// sequencing assertions that don't care about arguments.
    var log: [String] {
        calls.map { call in
            switch call {
            case .track: "track"
            case .identify: "identify"
            case .alias: "alias"
            case .reset: "reset"
            case .flush: "flush"
            case .setOptedOut(let optedOut): "consent(\(optedOut))"
            }
        }
    }
}

/// Records through a ``RecordingAnalyticsService``, but every `track` parks
/// after recording until ``release()``, so the plugin's queue backs up
/// behind the first one.
actor StallingAnalyticsService: AnalyticsService {
    let recorder = RecordingAnalyticsService()

    private var released = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private let trackParked = AsyncStream<Void>.makeStream()

    var log: [String] {
        get async { await recorder.log }
    }

    var trackedEvents: [AnalyticsEvent] {
        get async { await recorder.trackedEvents }
    }

    /// Lets every parked and future `track` call return.
    func release() {
        released = true
        for continuation in parked {
            continuation.resume()
        }
        parked.removeAll()
    }

    /// Suspends until a `track` call has parked, or throws on timeout.
    func trackStarted(timeout: Duration = .seconds(10)) async throws {
        try await waitForSignal(trackParked.stream, timeout: timeout)
    }

    func setOptedOut(_ optedOut: Bool) async {
        await recorder.setOptedOut(optedOut)
    }

    func track(_ event: AnalyticsEvent) async {
        await recorder.track(event)
        guard !released else { return }
        trackParked.continuation.yield()
        await withCheckedContinuation { parked.append($0) }
    }

    func identify(userID: String, properties: [String: AnalyticsValue]) async {
        await recorder.identify(userID: userID, properties: properties)
    }

    func alias(newID: String, previousID: String?) async {
        await recorder.alias(newID: newID, previousID: previousID)
    }

    func reset() async {
        await recorder.reset()
    }

    func flush() async {
        await recorder.flush()
    }
}

/// A service whose calls never return, for exercising flush timeouts.
actor HangingAnalyticsService: AnalyticsService {
    private func hang() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    func track(_ event: AnalyticsEvent) async { await hang() }
    func identify(userID: String, properties: [String: AnalyticsValue]) async { await hang() }
    func alias(newID: String, previousID: String?) async { await hang() }
    func reset() async { await hang() }
    func flush() async { await hang() }
}

/// Thrown when a test signal or background task fails to settle within its timeout.
struct AnalyticsTestTimeoutError: Error {}

/// Awaits the next element on `stream`, failing with ``AnalyticsTestTimeoutError`` after `timeout`.
func waitForSignal(
    _ stream: AsyncStream<Void>,
    timeout: Duration = .seconds(10)
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else {
                throw AnalyticsTestTimeoutError()
            }
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw AnalyticsTestTimeoutError()
        }
        defer { group.cancelAll() }
        _ = try await group.next()
    }
}

/// Awaits `task.value` with an upper bound, failing with ``AnalyticsTestTimeoutError`` on timeout.
func awaitWithTimeout<T: Sendable>(
    _ timeout: Duration = .seconds(15),
    task: Task<T, Never>
) async throws -> T {
    let (stream, continuation) = AsyncStream<Result<T, AnalyticsTestTimeoutError>>.makeStream()
    let watcher = Task {
        let value = await task.value
        continuation.yield(.success(value))
    }
    let timer = Task {
        do {
            try await Task.sleep(for: timeout)
            continuation.yield(.failure(AnalyticsTestTimeoutError()))
        } catch {
            // Cancelled before deadline.
        }
    }
    var settled = false
    defer {
        timer.cancel()
        watcher.cancel()
        continuation.finish()
        if !settled {
            task.cancel()
        }
    }
    var iterator = stream.makeAsyncIterator()
    guard let outcome = await iterator.next() else {
        try Task.checkCancellation()
        throw AnalyticsTestTimeoutError()
    }
    switch outcome {
    case .success(let value):
        settled = true
        return value
    case .failure(let error):
        throw error
    }
}

/// Polls `condition` on the main actor until it holds or `timeout` elapses.
@MainActor
@discardableResult
func poll(until condition: () -> Bool, timeout: Duration = .seconds(10)) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: .milliseconds(5))
    }
    return true
}
