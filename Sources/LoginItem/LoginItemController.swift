//
//  LoginItemController.swift
//  LoginItem
//
//  Optional macOS `SMAppService.mainApp` login-item helper with optimistic UI
//  updates, actual-status reconciliation, structured error logging, and
//  injectable test seams.
//

import Foundation
internal import HeirloomSupport
public import KeyValueStorage
#if canImport(Observation)
public import Observation
#endif
#if os(macOS) && canImport(ServiceManagement)
import ServiceManagement
#endif
#if canImport(os)
public import os
#endif

extension KVKey where Value == Bool {
    /// Default key used when mirroring ``LoginItemController/isEnabled`` into a
    /// ``/KeyValueStorage/KeyValueStore``.
    public static let launchAtLoginEnabled = KVKey<Bool>("heirloom.loginItem.enabled.v1")
}

/// Backing mechanism for reading and mutating an app's login-item registration.
///
/// The default macOS implementation (``SystemLoginItemBackend``) delegates to
/// `SMAppService.mainApp`. Non-macOS Apple platforms and Linux compile cleanly
/// as a no-op reporting `false` without linking `ServiceManagement`.
public protocol LoginItemBackend: Sendable {
    /// Returns `true` when the app is currently enabled as a login item.
    func isEnabled() -> Bool

    /// Registers (`true`) or unregisters (`false`) the app as a login item.
    ///
    /// - Parameter enabled: Desired login-item registration state.
    /// - Throws: An error if the backing service fails to register or
    ///   unregister the login item.
    func setEnabled(_ enabled: Bool) throws
}

/// Production ``LoginItemBackend`` backed by `SMAppService.mainApp` on macOS
/// and a no-op implementation on non-macOS Apple platforms and Linux.
public struct SystemLoginItemBackend: LoginItemBackend {
    /// `true` on macOS when `ServiceManagement` is available; `false` on iOS,
    /// iPadOS, Mac Catalyst, tvOS, watchOS, visionOS, and Linux.
    public static var isSupported: Bool {
        #if os(macOS) && canImport(ServiceManagement)
        true
        #else
        false
        #endif
    }

    /// Creates a system login-item backend.
    public init() {}

    /// Returns `SMAppService.mainApp.status == .enabled` on macOS, or `false`
    /// on unsupported platforms.
    public func isEnabled() -> Bool {
        #if os(macOS) && canImport(ServiceManagement)
        SMAppService.mainApp.status == .enabled
        #else
        false
        #endif
    }

    /// Calls `SMAppService.mainApp.register()` when `enabled` is `true` or
    /// `SMAppService.mainApp.unregister()` when `false` on macOS; no-op on
    /// unsupported platforms.
    ///
    /// - Parameter enabled: Desired login-item registration state.
    /// - Throws: Any `ServiceManagement` error thrown by
    ///   `SMAppService.mainApp.register()` or `unregister()` on macOS.
    public func setEnabled(_ enabled: Bool) throws {
        #if os(macOS) && canImport(ServiceManagement)
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        #else
        _ = enabled
        #endif
    }
}

#if canImport(Observation)
/// Observable `@MainActor` controller for managing a macOS app's "Launch at
/// Login" toggle backed by `SMAppService.mainApp`.
///
/// ``setEnabled(_:)`` updates ``isEnabled`` optimistically, calls the backing
/// service, logs any thrown error via `KitLogger`, and reconciles ``isEnabled``
/// back to the backend's actual status so the UI never diverges from System
/// Settings (for example, when approval is pending or registration throws).
/// Call ``sync()`` on foreground or settings reopen to pick up changes made
/// directly in System Settings.
@Observable
@MainActor
public final class LoginItemController {
    /// `true` on macOS when `ServiceManagement` is available; `false` on
    /// non-macOS platforms and Linux.
    public static var isSupported: Bool { SystemLoginItemBackend.isSupported }

    /// Current reconciled login-item registration state (`SMAppService.mainApp.status == .enabled`
    /// on macOS). Updated optimistically during ``setEnabled(_:)`` and settled
    /// to actual backend status before returning.
    public private(set) var isEnabled: Bool

    /// Human-readable description of the most recent failed ``setEnabled(_:)``
    /// attempt, or `nil`. Cleared on the next successful ``setEnabled(_:)``,
    /// when ``sync()`` observes a status change, or via ``clearError()``.
    public private(set) var lastError: String?

    private let isEnabledHandler: @MainActor () -> Bool
    private let setEnabledHandler: @MainActor (Bool) throws -> Void
    private let mirrorStore: (any KeyValueStore)?
    private let mirrorKey: KVKey<Bool>
    private let logger: KitLogger

    /// Creates a login-item controller backed by `backend` (defaults to
    /// ``SystemLoginItemBackend``) and optionally mirrors settled state into
    /// `mirrorStore`.
    ///
    /// - Parameters:
    ///   - backend: Backing login-item implementation. Defaults to
    ///     ``SystemLoginItemBackend``.
    ///   - mirrorStore: Optional ``/KeyValueStorage/KeyValueStore`` receiving
    ///     reconciled `Bool` state updates.
    ///   - mirrorKey: Storage key used inside `mirrorStore`. Defaults to
    ///     ``/KeyValueStorage/KVKey/launchAtLoginEnabled``.
    ///   - subsystem: Logging subsystem for error diagnostics.
    ///   - category: Logging category for error diagnostics.
    public convenience init(
        backend: any LoginItemBackend = SystemLoginItemBackend(),
        mirrorStore: (any KeyValueStore)? = nil,
        mirrorKey: KVKey<Bool> = .launchAtLoginEnabled,
        subsystem: String = "com.heirloomlogic.core",
        category: String = "loginItem"
    ) {
        self.init(
            isEnabledHandler: { backend.isEnabled() },
            setEnabledHandler: { try backend.setEnabled($0) },
            mirrorStore: mirrorStore,
            mirrorKey: mirrorKey,
            logger: KitLogger(subsystem: subsystem, category: category)
        )
    }

    #if canImport(os)
    /// Creates a login-item controller backed by `backend`, logging failures to
    /// the supplied `os.Logger`.
    ///
    /// - Parameters:
    ///   - backend: Backing login-item implementation. Defaults to
    ///     ``SystemLoginItemBackend``.
    ///   - mirrorStore: Optional ``/KeyValueStorage/KeyValueStore`` receiving
    ///     reconciled `Bool` state updates.
    ///   - mirrorKey: Storage key used inside `mirrorStore`. Defaults to
    ///     ``/KeyValueStorage/KVKey/launchAtLoginEnabled``.
    ///   - logger: `os.Logger` used for error diagnostics.
    public convenience init(
        backend: any LoginItemBackend = SystemLoginItemBackend(),
        mirrorStore: (any KeyValueStore)? = nil,
        mirrorKey: KVKey<Bool> = .launchAtLoginEnabled,
        logger: Logger
    ) {
        self.init(
            isEnabledHandler: { backend.isEnabled() },
            setEnabledHandler: { try backend.setEnabled($0) },
            mirrorStore: mirrorStore,
            mirrorKey: mirrorKey,
            logger: KitLogger(logger)
        )
    }
    #endif

    /// Creates a login-item controller with injectable closures for
    /// deterministic unit tests and SwiftUI previews without mutating host
    /// login items.
    ///
    /// - Parameters:
    ///   - isEnabled: Closure reading the actual login-item status.
    ///   - setEnabled: Closure attempting to register (`true`) or unregister
    ///     (`false`) the login item.
    ///   - mirrorStore: Optional ``/KeyValueStorage/KeyValueStore`` receiving
    ///     reconciled `Bool` state updates.
    ///   - mirrorKey: Storage key used inside `mirrorStore`. Defaults to
    ///     ``/KeyValueStorage/KVKey/launchAtLoginEnabled``.
    ///   - subsystem: Logging subsystem for error diagnostics.
    ///   - category: Logging category for error diagnostics.
    public convenience init(
        isEnabled: @escaping @MainActor () -> Bool,
        setEnabled: @escaping @MainActor (Bool) throws -> Void,
        mirrorStore: (any KeyValueStore)? = nil,
        mirrorKey: KVKey<Bool> = .launchAtLoginEnabled,
        subsystem: String = "com.heirloomlogic.core",
        category: String = "loginItem"
    ) {
        self.init(
            isEnabledHandler: isEnabled,
            setEnabledHandler: setEnabled,
            mirrorStore: mirrorStore,
            mirrorKey: mirrorKey,
            logger: KitLogger(subsystem: subsystem, category: category)
        )
    }

    #if canImport(os)
    /// Creates a login-item controller with injectable closures, logging
    /// failures to the supplied `os.Logger`.
    ///
    /// - Parameters:
    ///   - isEnabled: Closure reading the actual login-item status.
    ///   - setEnabled: Closure attempting to register (`true`) or unregister
    ///     (`false`) the login item.
    ///   - mirrorStore: Optional ``/KeyValueStorage/KeyValueStore`` receiving
    ///     reconciled `Bool` state updates.
    ///   - mirrorKey: Storage key used inside `mirrorStore`. Defaults to
    ///     ``/KeyValueStorage/KVKey/launchAtLoginEnabled``.
    ///   - logger: `os.Logger` used for error diagnostics.
    public convenience init(
        isEnabled: @escaping @MainActor () -> Bool,
        setEnabled: @escaping @MainActor (Bool) throws -> Void,
        mirrorStore: (any KeyValueStore)? = nil,
        mirrorKey: KVKey<Bool> = .launchAtLoginEnabled,
        logger: Logger
    ) {
        self.init(
            isEnabledHandler: isEnabled,
            setEnabledHandler: setEnabled,
            mirrorStore: mirrorStore,
            mirrorKey: mirrorKey,
            logger: KitLogger(logger)
        )
    }
    #endif

    private init(
        isEnabledHandler: @escaping @MainActor () -> Bool,
        setEnabledHandler: @escaping @MainActor (Bool) throws -> Void,
        mirrorStore: (any KeyValueStore)?,
        mirrorKey: KVKey<Bool>,
        logger: KitLogger
    ) {
        self.isEnabledHandler = isEnabledHandler
        self.setEnabledHandler = setEnabledHandler
        self.mirrorStore = mirrorStore
        self.mirrorKey = mirrorKey
        self.logger = logger
        let initial = isEnabledHandler()
        self.isEnabled = initial
        mirrorToStoreIfNeeded(initial)
    }

    /// Attempts to register (`true`) or unregister (`false`) the app as a login
    /// item.
    ///
    /// Sets ``isEnabled`` optimistically before invoking the backend, logs any
    /// thrown error, and reconciles ``isEnabled`` (and any configured
    /// `mirrorStore`) to the backend's actual status before returning.
    ///
    /// - Parameter enabled: Desired login-item registration state.
    /// - Returns: `true` if the backend call succeeded without throwing and the
    ///   reconciled status matches `enabled`; `false` otherwise.
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        if isEnabled != enabled {
            isEnabled = enabled
        }

        let succeeded: Bool
        do {
            try setEnabledHandler(enabled)
            if lastError != nil {
                lastError = nil
            }
            succeeded = true
        } catch {
            let action = enabled ? "enable" : "disable"
            logger.error(
                "Failed to \(action) login item",
                privateDetail: error.localizedDescription
            )
            lastError = error.localizedDescription
            succeeded = false
        }

        let settled = isEnabledHandler()
        applySettledState(settled)
        return succeeded && settled == enabled
    }

    /// Reconciles ``isEnabled`` (and any configured `mirrorStore`) against the
    /// backend's current status.
    ///
    /// Call on app foreground or when opening Settings to pick up changes made
    /// outside the app in System Settings. Clears ``lastError`` if the
    /// reconciled status changed.
    ///
    /// - Returns: The reconciled ``isEnabled`` state.
    @discardableResult
    public func sync() -> Bool {
        let previous = isEnabled
        let settled = isEnabledHandler()
        if settled != previous, lastError != nil {
            lastError = nil
        }
        applySettledState(settled)
        return settled
    }

    /// Clears ``lastError``.
    public func clearError() {
        if lastError != nil {
            lastError = nil
        }
    }

    private func applySettledState(_ settled: Bool) {
        if isEnabled != settled {
            isEnabled = settled
        }
        mirrorToStoreIfNeeded(settled)
    }

    private func mirrorToStoreIfNeeded(_ value: Bool) {
        guard let mirrorStore else { return }
        if mirrorStore.value(mirrorKey) != value {
            _ = mirrorStore.setValue(value, for: mirrorKey)
        }
    }
}
#endif
