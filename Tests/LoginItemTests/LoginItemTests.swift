//
//  LoginItemTests.swift
//  LoginItemTests
//
//  Tests for `LoginItemController`, `LoginItemBackend`, and
//  `SystemLoginItemBackend`.
//

import Foundation
import KeyValueStorage
import LoginItem
import Synchronization
import Testing
#if canImport(os)
import os
#endif

// MARK: - Test Doubles

private struct LoginItemTestError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class StubLoginItemBackend: LoginItemBackend {
    private struct State {
        var enabled: Bool
        var setCalls: [Bool] = []
        var nextError: (any Error)?
        var settleOverride: Bool?
    }

    private let state: Mutex<State>

    init(enabled: Bool = false) {
        self.state = Mutex(State(enabled: enabled))
    }

    var currentEnabled: Bool {
        get { state.withLock { $0.enabled } }
        set { state.withLock { $0.enabled = newValue } }
    }

    var setCalls: [Bool] {
        state.withLock { $0.setCalls }
    }

    func failNext(with error: any Error) {
        state.withLock { $0.nextError = error }
    }

    func overrideSettledStatus(_ value: Bool?) {
        state.withLock { $0.settleOverride = value }
    }

    func isEnabled() -> Bool {
        state.withLock { $0.enabled }
    }

    func setEnabled(_ enabled: Bool) throws {
        try state.withLock { state in
            state.setCalls.append(enabled)
            if let error = state.nextError {
                state.nextError = nil
                throw error
            }
            state.enabled = state.settleOverride ?? enabled
        }
    }
}

private final class CountingKeyValueStore: KeyValueStore {
    private let backing = InMemoryKeyValueStore()
    private let writeCounter = Mutex(0)

    var writeCount: Int { writeCounter.withLock { $0 } }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        writeCounter.withLock { $0 += 1 }
        return backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        backing.contains(key)
    }
}

// MARK: - Tests

@Suite("LoginItem")
@MainActor
struct LoginItemTests {
    @Test("Platform support flag matches macOS ServiceManagement availability")
    func platformSupportFlag() {
        #if os(macOS) && canImport(ServiceManagement)
        #expect(SystemLoginItemBackend.isSupported == true)
        #expect(LoginItemController.isSupported == true)
        #else
        #expect(SystemLoginItemBackend.isSupported == false)
        #expect(LoginItemController.isSupported == false)
        let systemBackend = SystemLoginItemBackend()
        #expect(systemBackend.isEnabled() == false)
        #expect(throws: Never.self) {
            try systemBackend.setEnabled(true)
            try systemBackend.setEnabled(false)
        }
        #expect(systemBackend.isEnabled() == false)
        #endif
    }

    @Test("Optimistically updates isEnabled during setEnabled and reconciles to actual backend status")
    func optimisticUpdateAndActualStatusReconciliation() {
        @MainActor
        final class ClosureState {
            var systemEnabled = false
            var observedOptimisticValues: [Bool] = []
            var simulateApprovalPending = false
            weak var controller: LoginItemController?
        }

        let state = ClosureState()
        let controller = LoginItemController(
            isEnabled: { state.systemEnabled },
            setEnabled: { desired in
                if let current = state.controller {
                    state.observedOptimisticValues.append(current.isEnabled)
                }
                if !state.simulateApprovalPending {
                    state.systemEnabled = desired
                }
            }
        )
        state.controller = controller

        #expect(controller.isEnabled == false)
        #expect(controller.lastError == nil)

        // 1. Standard enable succeeds and settles to true.
        let enabledResult = controller.setEnabled(true)
        #expect(enabledResult == true)
        #expect(state.observedOptimisticValues == [true])
        #expect(controller.isEnabled == true)
        #expect(controller.lastError == nil)

        // 2. Standard disable succeeds and settles to false.
        let disabledResult = controller.setEnabled(false)
        #expect(disabledResult == true)
        #expect(state.observedOptimisticValues == [true, false])
        #expect(controller.isEnabled == false)
        #expect(controller.lastError == nil)

        // 3. Approval-gated enable updates optimistically, then reconciles back to actual false.
        state.simulateApprovalPending = true
        let pendingResult = controller.setEnabled(true)
        #expect(pendingResult == false)
        #expect(state.observedOptimisticValues == [true, false, true])
        #expect(controller.isEnabled == false)
        #expect(controller.lastError == nil)
    }

    @Test("Logs and recovers from registration/unregistration errors without diverging from actual status")
    func errorRecoveryReconcilesToActualStatus() {
        let backend = StubLoginItemBackend(enabled: false)
        let mirror = CountingKeyValueStore()
        let controller = LoginItemController(backend: backend, mirrorStore: mirror)

        #expect(controller.isEnabled == false)
        #expect(mirror.value(.launchAtLoginEnabled) == false)
        #expect(mirror.writeCount == 1)

        // 1. Failed enable rolls back to actual false and records error without mirroring true.
        backend.failNext(with: LoginItemTestError(message: "Operation not permitted"))
        #expect(controller.setEnabled(true) == false)
        #expect(controller.isEnabled == false)
        #expect(controller.lastError == "Operation not permitted")
        #expect(mirror.value(.launchAtLoginEnabled) == false)
        #expect(mirror.writeCount == 1)

        // 2. Subsequent successful enable clears lastError and mirrors true.
        #expect(controller.setEnabled(true) == true)
        #expect(controller.isEnabled == true)
        #expect(controller.lastError == nil)
        #expect(mirror.value(.launchAtLoginEnabled) == true)
        #expect(mirror.writeCount == 2)

        // 3. Failed disable rolls back to actual true and records error.
        backend.failNext(with: LoginItemTestError(message: "Unregister failed"))
        #expect(controller.setEnabled(false) == false)
        #expect(controller.isEnabled == true)
        #expect(controller.lastError == "Unregister failed")
        #expect(mirror.value(.launchAtLoginEnabled) == true)

        // 4. Failed disable when already disabled still reports failure and records error.
        backend.currentEnabled = false
        backend.failNext(with: LoginItemTestError(message: "Job not found"))
        #expect(controller.setEnabled(false) == false)
        #expect(controller.isEnabled == false)
        #expect(controller.lastError == "Job not found")
        #expect(mirror.value(.launchAtLoginEnabled) == false)

        // 5. clearError clears lastError explicitly.
        controller.clearError()
        #expect(controller.lastError == nil)
    }

    @Test("sync reconciles external System Settings changes, updates mirror store, and clears stale error on change")
    func syncReconcilesExternalSystemSettingsChanges() {
        let backend = StubLoginItemBackend(enabled: false)
        let mirror = CountingKeyValueStore()
        let customKey = KVKey<Bool>("custom.launchAtLogin")
        let controller = LoginItemController(
            backend: backend,
            mirrorStore: mirror,
            mirrorKey: customKey
        )

        #expect(controller.isEnabled == false)
        #expect(mirror.value(customKey) == false)
        #expect(mirror.writeCount == 1)

        // Unchanged sync does not perform redundant mirror writes or wipe an active error.
        backend.failNext(with: LoginItemTestError(message: "Needs user approval"))
        #expect(controller.setEnabled(true) == false)
        #expect(controller.lastError == "Needs user approval")

        #expect(controller.sync() == false)
        #expect(controller.isEnabled == false)
        #expect(controller.lastError == "Needs user approval")
        #expect(mirror.writeCount == 1)

        // External System Settings enable reconciles isEnabled to true, updates mirror, and clears lastError.
        backend.currentEnabled = true
        #expect(controller.sync() == true)
        #expect(controller.isEnabled == true)
        #expect(controller.lastError == nil)
        #expect(mirror.value(customKey) == true)
        #expect(mirror.writeCount == 2)

        // Repeat sync at same state performs no redundant mirror writes.
        #expect(controller.sync() == true)
        #expect(mirror.writeCount == 2)

        // External System Settings disable reconciles back to false.
        backend.currentEnabled = false
        #expect(controller.sync() == false)
        #expect(controller.isEnabled == false)
        #expect(mirror.value(customKey) == false)
        #expect(mirror.writeCount == 3)
    }

    @Test("Hydrates initial enabled state and supports os.Logger initializers")
    func initialHydrationAndLoggerOverloads() {
        let backend = StubLoginItemBackend(enabled: true)
        let controller = LoginItemController(backend: backend)
        #expect(controller.isEnabled == true)

        #if canImport(os)
        let logger = Logger(subsystem: "com.heirloomlogic.tests", category: "loginItem")
        let loggerBackendController = LoginItemController(backend: backend, logger: logger)
        #expect(loggerBackendController.isEnabled == true)

        var flag = false
        let loggerClosureController = LoginItemController(
            isEnabled: { flag },
            setEnabled: { flag = $0 },
            logger: logger
        )
        #expect(loggerClosureController.setEnabled(true) == true)
        #expect(loggerClosureController.isEnabled == true)
        #endif
    }
}
