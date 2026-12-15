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
    /// - Parameter scene: Active `UIWindowScene` where the prompt should appear.
    /// - Returns: `true` if StoreKit's `AppStore.requestReview(in:)` was invoked.
    @discardableResult
    public func requestReviewIfEligible(in scene: UIWindowScene) async -> Bool {
        await presentPendingPromptWhenActive(
            currentPhase: { Self.scenePhase(for: scene.activationState) },
            waitForActivation: { await Self.waitForSceneActivation(scene: scene) },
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
    /// - Parameter viewController: Hosting `NSViewController` for the prompt.
    /// - Returns: `true` if StoreKit's `AppStore.requestReview(in:)` was invoked.
    @discardableResult
    public func requestReviewIfEligible(in viewController: NSViewController) async -> Bool {
        await presentPendingPromptWhenActive(
            currentPhase: { .active },
            waitForActivation: { true },
            requestReview: { AppStore.requestReview(in: viewController) }
        )
    }
}
#endif
