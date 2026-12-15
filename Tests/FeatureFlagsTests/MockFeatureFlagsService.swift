//
//  MockFeatureFlagsService.swift
//  FeatureFlagsTests
//

import Foundation
import Synchronization

@testable import FeatureFlags

/// A custom service whose fetch ignores cancellation until explicitly released.
final class HangingFeatureFlagsService: FeatureFlagsService, Sendable {
    private struct State {
        var parkedCount = 0
        var released = false
        var parked: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func fetch() async throws -> FeatureFlagsConfig {
        await withCheckedContinuation { continuation in
            let alreadyReleased = state.withLock { s -> Bool in
                s.parkedCount += 1
                if s.released { return true }
                s.parked.append(continuation)
                return false
            }
            if alreadyReleased {
                continuation.resume()
            }
        }
        return .empty
    }

    func waitUntilParked(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while state.withLock({ $0.parkedCount == 0 }) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func release() {
        let continuations = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.released = true
            let drained = s.parked
            s.parked.removeAll()
            return drained
        }
        for continuation in continuations {
            continuation.resume()
        }
    }
}

/// Test-only service that returns a preconfigured config or throws.
final class MockFeatureFlagsService: FeatureFlagsService, Sendable {
    enum Outcome: Sendable {
        case success(FeatureFlagsConfig)
        case failure(any Error)
    }

    private struct State {
        var outcome: Outcome
        var fetchCount = 0
    }

    private let state: Mutex<State>

    var outcome: Outcome {
        get { state.withLock { $0.outcome } }
        set { state.withLock { $0.outcome = newValue } }
    }

    var fetchCount: Int {
        state.withLock { $0.fetchCount }
    }

    init(outcome: Outcome) {
        self.state = Mutex(State(outcome: outcome))
    }

    func fetch() async throws -> FeatureFlagsConfig {
        let outcome = state.withLock { state -> Outcome in
            state.fetchCount += 1
            return state.outcome
        }
        switch outcome {
        case .success(let config): return config
        case .failure(let error): throw error
        }
    }
}
