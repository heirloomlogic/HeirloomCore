//
//  ReviewPromptPresentation.swift
//  ReviewPrompt
//
//  Imperative UIKit / AppKit review-prompt presentation helpers.
//

#if canImport(StoreKit) && canImport(UIKit) && (os(iOS) || os(visionOS))
import Foundation
internal import StoreKit
import Synchronization
public import UIKit

extension ReviewPromptController {
    /// Requests an App Store review in `scene` if all throttling conditions are
    /// satisfied, waiting across transient `.inactive` sheet transitions until
    /// the scene settles in `.foregroundActive`.
    ///
    /// - Parameters:
    ///   - scene: Active `UIWindowScene` where the prompt should appear.
    ///   - canPresent: Optional readiness check evaluated before waiting and
    ///     again after ``ReviewPromptConfiguration/presentationDelay``. A
    ///     `false` result cancels the prompt without recording it.
    /// - Returns: `true` if StoreKit's `AppStore.requestReview(in:)` was invoked.
    @discardableResult
    public func requestReviewIfEligible(
        in scene: UIWindowScene,
        canPresent: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        await presentPendingPromptWhenActive(
            currentPhase: { Self.scenePhase(for: scene.activationState) },
            waitForActivation: { await Self.waitForSceneActivation(scene: scene) },
            canPresent: canPresent,
            requestReview: { AppStore.requestReview(in: scene) }
        )
    }

    private static func scenePhase(for state: UIScene.ActivationState) -> ReviewScenePhase {
        switch state {
        case .foregroundActive:
            .active
        case .foregroundInactive:
            .inactive
        case .background, .unattached:
            .background
        @unknown default:
            .background
        }
    }

    private static func waitForSceneActivation(
        scene: UIWindowScene,
        center: NotificationCenter = .default
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let box = MainActorWaiterBox()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiter = SceneActivationWaiter(
                    center: center,
                    scene: scene,
                    continuation: continuation
                )
                box.waiter = waiter
                if Task.isCancelled {
                    waiter.cancel()
                    return
                }
                // The scene may have changed state before the observers were added.
                switch Self.scenePhase(for: scene.activationState) {
                case .active:
                    waiter.complete(true)
                case .background:
                    waiter.complete(false)
                case .inactive:
                    break
                }
            }
        } onCancel: {
            Task { @MainActor in
                box.take()?.cancel()
            }
        }
        _ = box.take()
        return result
    }
}

@MainActor
private final class MainActorWaiterBox {
    var waiter: SceneActivationWaiter?

    func take() -> SceneActivationWaiter? {
        let current = waiter
        waiter = nil
        return current
    }
}

private final class SceneActivationWaiter: NSObject {
    private let center: NotificationCenter
    private let continuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)

    init(
        center: NotificationCenter,
        scene: AnyObject,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.center = center
        self.continuation.withLock { $0 = continuation }
        super.init()
        center.addObserver(
            self,
            selector: #selector(didActivate(_:)),
            name: UIScene.didActivateNotification,
            object: scene
        )
        center.addObserver(
            self,
            selector: #selector(didLeaveForeground(_:)),
            name: UIScene.didEnterBackgroundNotification,
            object: scene
        )
        center.addObserver(
            self,
            selector: #selector(didLeaveForeground(_:)),
            name: UIScene.didDisconnectNotification,
            object: scene
        )
    }

    deinit {
        finish(with: false)
    }

    func cancel() {
        finish(with: false)
    }

    func complete(_ value: Bool) {
        finish(with: value)
    }

    @objc private func didActivate(_ notification: Notification) {
        _ = notification
        finish(with: true)
    }

    @objc private func didLeaveForeground(_ notification: Notification) {
        _ = notification
        finish(with: false)
    }

    private func finish(with value: Bool) {
        center.removeObserver(self)
        let pending = continuation.withLock { slot -> CheckedContinuation<Bool, Never>? in
            let taken = slot
            slot = nil
            return taken
        }
        pending?.resume(returning: value)
    }
}
#elseif canImport(StoreKit) && canImport(AppKit) && os(macOS)
public import AppKit
internal import StoreKit

extension ReviewPromptController {
    /// Requests an App Store review in `viewController` if all throttling
    /// conditions are satisfied, honoring the configured settle delay.
    ///
    /// The prompt is presented only while the app is active and the view
    /// controller's window is visible. A closed, hidden, or unattached window
    /// cancels the prompt, and so does an inactive app; nothing is recorded
    /// in either case, so the prompt can be requested again later.
    ///
    /// - Parameters:
    ///   - viewController: Hosting `NSViewController` for the prompt.
    ///   - canPresent: Optional readiness check evaluated before the settle
    ///     delay and again after it. A `false` result cancels the prompt
    ///     without recording it.
    /// - Returns: `true` if StoreKit's `AppStore.requestReview(in:)` was invoked.
    @discardableResult
    public func requestReviewIfEligible(
        in viewController: NSViewController,
        canPresent: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        await presentPendingPromptWhenActive(
            currentPhase: {
                Self.macScenePhase(isWindowVisible: viewController.viewIfLoaded?.window?.isVisible) {
                    NSApplication.shared.isActive
                }
            },
            waitForActivation: { false },
            canPresent: canPresent,
            requestReview: { AppStore.requestReview(in: viewController) }
        )
    }

    /// Maps window visibility (`nil` when there is no window) and app activity
    /// to a scene phase. `isAppActive` is only evaluated for a visible window.
    static func macScenePhase(
        isWindowVisible: Bool?,
        isAppActive: () -> Bool
    ) -> ReviewScenePhase {
        guard isWindowVisible == true else { return .background }
        return isAppActive() ? .active : .inactive
    }
}
#endif
