//
//  ReviewPromptModifier.swift
//  ReviewPrompt
//
//  SwiftUI environment key and view modifier driving StoreKit review prompts
//  across iOS, iPadOS, Mac Catalyst, macOS, and visionOS (no-op on tvOS/watchOS).
//

#if canImport(SwiftUI)
import Foundation
import KeyValueStorage
public import SwiftUI
#if canImport(StoreKit)
import StoreKit
#endif

extension EnvironmentValues {
    /// Review-prompt controller injected into the SwiftUI environment.
    @Entry public var reviewPromptController: ReviewPromptController? = nil
}

extension View {
    /// Injects `controller` into the SwiftUI environment as
    /// `\.reviewPromptController`.
    ///
    /// - Parameter controller: Shared ``ReviewPromptController``.
    /// - Returns: A view whose subtree can read `@Environment(\.reviewPromptController)`.
    public func reviewPromptController(_ controller: ReviewPromptController) -> some View {
        environment(\.reviewPromptController, controller)
    }

    /// Observes `controller` and invokes StoreKit's `requestReview` when a
    /// queued prompt settles in an active foreground scene.
    ///
    /// Survives transient iOS `.inactive` transitions (for example when
    /// dismissing a modal sheet) and automatically cancels if the scene moves
    /// to `.background`. Safe no-op on tvOS and watchOS.
    ///
    /// `canPresent` is checked when a prompt is scheduled and again after
    /// ``ReviewPromptConfiguration/presentationDelay``, right before the prompt
    /// is recorded. Return `false` while a sheet, popover, or error is showing,
    /// or while an AppKit-hosted window is hidden; the queued prompt is then
    /// cancelled without recording a prompt date or using annual quota.
    ///
    /// - Parameters:
    ///   - controller: Shared ``ReviewPromptController``.
    ///   - canPresent: Optional readiness check evaluated on the main actor.
    /// - Returns: A view wired to present StoreKit review prompts.
    public func reviewPrompt(
        controller: ReviewPromptController,
        canPresent: (@MainActor () -> Bool)? = nil
    ) -> some View {
        modifier(ReviewPromptModifier(controller: controller, canPresent: canPresent))
            .environment(\.reviewPromptController, controller)
    }
}

private struct ReviewPromptModifier: ViewModifier {
    let controller: ReviewPromptController
    let canPresent: (@MainActor () -> Bool)?

    #if canImport(StoreKit) && (os(iOS) || os(macOS) || os(visionOS))
    @Environment(\.requestReview) private var requestReview
    @Environment(\.scenePhase) private var scenePhase
    @SwiftUI.State private var liveState = ReviewPresentationStateBox()

    private let gate = ReviewPresentationGate()

    func body(content: Content) -> some View {
        let _ = liveState.updateCanPresent(canPresent)
        let currentPhase = ReviewScenePhase(scenePhase)
        let taskID = ReviewPresentationTaskID(
            controllerID: controller.instanceID,
            promptID: controller.pendingPromptID,
            isActive: currentPhase == .active
        )

        content
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                let mapped = ReviewScenePhase(newPhase)
                liveState.updatePhase(mapped)
                if gate.shouldCancelPendingPrompt(on: mapped) {
                    controller.cancelPendingPrompt()
                }
            }
            .task(id: taskID) {
                guard
                    gate.shouldSchedulePresentation(
                        promptID: controller.pendingPromptID,
                        phase: currentPhase
                    )
                else {
                    return
                }
                guard let promptID = controller.pendingPromptID else { return }
                let liveState = self.liveState
                let requestReview = self.requestReview
                _ = await controller.presentScheduledPrompt(
                    id: promptID,
                    phaseAfterDelay: { liveState.currentPhaseOrFallback(currentPhase) },
                    canPresent: { liveState.evaluateCanPresent() },
                    requestReview: { requestReview() }
                )
            }
    }
    #else
    func body(content: Content) -> some View {
        content
    }
    #endif
}

@MainActor
private final class ReviewPresentationStateBox {
    private var observedPhase: ReviewScenePhase?
    private var canPresent: (@MainActor () -> Bool)?

    func updatePhase(_ phase: ReviewScenePhase) {
        observedPhase = phase
    }

    func currentPhaseOrFallback(_ fallback: ReviewScenePhase) -> ReviewScenePhase {
        observedPhase ?? fallback
    }

    func updateCanPresent(_ canPresent: (@MainActor () -> Bool)?) {
        self.canPresent = canPresent
    }

    func evaluateCanPresent() -> Bool {
        canPresent?() ?? true
    }
}

private struct ReviewPresentationTaskID: Equatable {
    let controllerID: UUID
    let promptID: UUID?
    let isActive: Bool
}

extension ReviewScenePhase {
    init(_ scenePhase: ScenePhase) {
        switch scenePhase {
        case .active:
            self = .active
        case .inactive:
            self = .inactive
        case .background:
            self = .background
        @unknown default:
            self = .background
        }
    }
}

#Preview("Review Prompt Modifier") {
    let store = InMemoryKeyValueStore()
    let controller = ReviewPromptController(store: store)
    VStack(spacing: 12) {
        Text("Launches: \(controller.history.launchCount)")
        Button("Record Positive Action") {
            controller.recordPositiveEvent(requestReviewIfEligible: true)
        }
    }
    .padding()
    .reviewPrompt(controller: controller)
}
#endif
