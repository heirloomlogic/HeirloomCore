//
//  ReviewPresentationGate.swift
//  ReviewPrompt
//
//  Pure state machine coordinating pending review requests across scene-phase
//  transitions (especially iOS `.inactive` sheet dismissal transitions).
//

import Foundation

enum ReviewScenePhase: Sendable, Equatable {
    case active
    case inactive
    case background
}

struct ReviewPresentationGate: Sendable, Equatable {
    /// Moving to `.inactive` (for example while a system sheet or control
    /// center animates away) preserves the pending prompt so presentation fires
    /// once the scene settles back into `.active`. Only `.background` cancels.
    func shouldCancelPendingPrompt(on newPhase: ReviewScenePhase) -> Bool {
        newPhase == .background
    }

    func shouldSchedulePresentation(
        promptID: UUID?,
        phase: ReviewScenePhase
    ) -> Bool {
        promptID != nil && phase == .active
    }
}
