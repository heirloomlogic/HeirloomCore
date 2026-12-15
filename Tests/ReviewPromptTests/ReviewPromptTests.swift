//
//  ReviewPromptTests.swift
//  ReviewPromptTests
//
//  Tests persisted history, throttling rules, cooldowns, clock-rollback
//  resilience, unreadable-store fail-closed behavior, and scene transitions.
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import ReviewPrompt

#if canImport(SwiftUI)
import SwiftUI
#endif

@Suite("ReviewPrompt")
@MainActor
struct ReviewPromptTests {
    @Test("never prompts on launch #1 even when configured thresholds are aggressive")
    func neverPromptsOnLaunchOne() {
        let store = InMemoryKeyValueStore()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 1,
            minimumPositiveEvents: 0,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .zero,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )
        #expect(config.minimumLaunchCount == 2)
        #expect(config.minimumPositiveEvents == 1)

        let controller = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0" },
            now: { start },
            isSupported: true
        )

        controller.recordLaunch()
        controller.recordPositiveEvent(count: 5)

        #expect(controller.eligibility() == .insufficientLaunches(current: 1, required: 2))
        #expect(controller.requestReviewIfEligible() == false)
        #expect(controller.hasPendingPrompt == false)
    }

    @Test("enforces launch count, age since install, and positive events, then persists across instances")
    func thresholdProgressionAndPersistence() throws {
        let store = InMemoryKeyValueStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)

        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 3,
            minimumPositiveEvents: 2,
            minimumTimeSinceFirstLaunch: .seconds(3 * 86_400),
            cooldown: .seconds(30 * 86_400),
            maxPromptsPerYear: 3,
            promptOncePerVersion: true,
            paywallCooldown: .seconds(86_400),
            errorCooldown: .seconds(86_400),
            presentationDelay: .zero
        )

        let firstSession = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        firstSession.recordLaunch()
        firstSession.recordLaunch()
        #expect(firstSession.eligibility() == .insufficientLaunches(current: 2, required: 3))

        firstSession.recordLaunch()
        if case .insufficientTimeSinceFirstLaunch = firstSession.eligibility() {
        } else {
            Issue.record("Expected insufficientTimeSinceFirstLaunch")
        }

        // Advance past 3 days, still need 2 positive events.
        clock.withLock { $0 = t0.addingTimeInterval(3 * 86_400 + 1) }
        #expect(firstSession.eligibility() == .insufficientPositiveEvents(current: 0, required: 2))
        #expect(firstSession.recordPositiveEvent(requestReviewIfEligible: true) == false)
        #expect(firstSession.eligibility() == .insufficientPositiveEvents(current: 1, required: 2))

        // Rehydrate in a second controller sharing the same KeyValueStore.
        let secondSession = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        #expect(secondSession.history.launchCount == 3)
        #expect(secondSession.history.positiveEventsSinceLastPrompt == 1)
        #expect(secondSession.recordPositiveEvent(requestReviewIfEligible: true) == true)
        #expect(secondSession.hasPendingPrompt == true)

        let promptID = try #require(secondSession.pendingPromptID)
        #expect(secondSession.consumePendingPrompt(id: promptID) == true)
        #expect(secondSession.hasPendingPrompt == false)
        #expect(secondSession.history.promptDates.count == 1)
        #expect(secondSession.history.positiveEventsSinceLastPrompt == 0)
        #expect(secondSession.history.lastPromptedVersion == "1.0.0")
        #expect(
            secondSession.eligibility()
                == .insufficientPositiveEvents(current: 0, required: 2)
        )
        secondSession.recordPositiveEvent(count: 2)
        #expect(secondSession.eligibility() == .alreadyPromptedForVersion("1.0.0"))
    }

    @Test("suppresses after paywall and error interactions and cancels already-queued prompts")
    func paywallAndErrorCooldowns() {
        let store = InMemoryKeyValueStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .zero,
            paywallCooldown: .seconds(3_600),
            errorCooldown: .seconds(7_200),
            presentationDelay: .zero
        )
        let controller = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()
        #expect(controller.requestReviewIfEligible() == true)
        #expect(controller.hasPendingPrompt == true)

        // Paywall interaction cancels queued prompt and suppresses during cooldown.
        controller.recordPaywallInteraction()
        #expect(controller.hasPendingPrompt == false)
        if case .suppressedAfterPaywall = controller.eligibility() {
        } else {
            Issue.record("Expected suppressedAfterPaywall")
        }
        #expect(controller.requestReviewIfEligible() == false)

        // Advance past paywall cooldown (1h), then trigger an error.
        clock.withLock { $0 = t0.addingTimeInterval(3_601) }
        #expect(controller.eligibility() == .eligible)

        controller.recordError()
        if case .suppressedAfterError = controller.eligibility() {
        } else {
            Issue.record("Expected suppressedAfterError")
        }
        #expect(controller.requestReviewIfEligible() == false)

        // Advance past error cooldown (2h) -> eligible again.
        clock.withLock { $0 = t0.addingTimeInterval(3_601 + 7_201) }
        #expect(controller.eligibility() == .eligible)
    }

    @Test("enforces version gating, cooldown interval, and rolling 365-day annual limit")
    func cooldownVersionAndAnnualCap() throws {
        let store = InMemoryKeyValueStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)
        let version = Mutex("1.0")
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .seconds(10 * 86_400),
            maxPromptsPerYear: 2,
            promptOncePerVersion: true,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )
        let controller = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { version.withLock { $0 } },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()

        #expect(controller.requestReviewIfEligible() == true)
        #expect(try controller.consumePendingPrompt(id: #require(controller.pendingPromptID)) == true)
        #expect(
            controller.eligibility()
                == .insufficientPositiveEvents(current: 0, required: 1)
        )
        controller.recordPositiveEvent()
        #expect(controller.eligibility() == .alreadyPromptedForVersion("1.0"))

        // Bump version before cooldown expires -> still blocked by cooldown.
        version.withLock { $0 = "1.1" }
        clock.withLock { $0 = t0.addingTimeInterval(5 * 86_400) }
        if case .inCooldown = controller.eligibility() {
        } else {
            Issue.record("Expected inCooldown after version bump")
        }

        // Advance past 10-day cooldown -> second prompt succeeds.
        clock.withLock { $0 = t0.addingTimeInterval(11 * 86_400) }
        #expect(controller.requestReviewIfEligible() == true)
        #expect(try controller.consumePendingPrompt(id: #require(controller.pendingPromptID)) == true)

        // Bump to 1.2 past cooldown -> still blocked by rolling 365-day cap of 2.
        version.withLock { $0 = "1.2" }
        controller.recordPositiveEvent()
        clock.withLock { $0 = t0.addingTimeInterval(30 * 86_400) }
        #expect(controller.eligibility() == .annualLimitReached(count: 2, limit: 2))

        // Advance past 365 days from prompt #1 -> oldest drops out of rolling window.
        clock.withLock { $0 = t0.addingTimeInterval(366 * 86_400) }
        #expect(controller.eligibility() == .eligible)
        #expect(controller.requestReviewIfEligible() == true)
        #expect(try controller.consumePendingPrompt(id: #require(controller.pendingPromptID)) == true)
        // Old prompt #1 was pruned when recording prompt #3.
        #expect(controller.history.promptDates.count == 2)
    }

    @Test("fails closed on wall-clock rollback")
    func clockRollbackFailsClosed() throws {
        let store = InMemoryKeyValueStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)
        let version = Mutex("1.0")
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .seconds(86_400),
            cooldown: .seconds(86_400),
            maxPromptsPerYear: 3,
            promptOncePerVersion: true,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )
        let controller = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { version.withLock { $0 } },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()

        clock.withLock { $0 = t0.addingTimeInterval(2 * 86_400) }
        #expect(controller.requestReviewIfEligible() == true)
        #expect(try controller.consumePendingPrompt(id: #require(controller.pendingPromptID)) == true)

        // Move wall clock backward behind firstLaunchAt / lastPromptDate.
        version.withLock { $0 = "2.0" }
        controller.recordPositiveEvent()
        clock.withLock { $0 = t0.addingTimeInterval(-3_600) }
        #expect(controller.eligibility().isEligible == false)
    }

    @Test("fails closed when store is unreadable and recovers without clobbering stored history")
    func unreadableStorePreservesHistoryAndRecovers() throws {
        let store = InMemoryKeyValueStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let existing = ReviewPromptHistory(
            launchCount: 4,
            firstLaunchAt: t0,
            positiveEventCount: 5,
            positiveEventsSinceLastPrompt: 5,
            promptDates: [],
            lastPromptedVersion: nil
        )
        store.setValue(existing, for: .reviewPromptHistory)
        store.setUnreadable(true, for: .reviewPromptHistory)

        let controller = ReviewPromptController(
            store: store,
            configuration: ReviewPromptConfiguration(
                minimumLaunchCount: 2,
                minimumPositiveEvents: 1,
                minimumTimeSinceFirstLaunch: .zero,
                cooldown: .zero,
                paywallCooldown: .zero,
                errorCooldown: .zero,
                presentationDelay: .zero
            ),
            appVersion: { "1.0" },
            now: { t0.addingTimeInterval(86_400) },
            isSupported: true
        )

        #expect(controller.eligibility() == .storeUnreadable)
        controller.recordLaunch()
        #expect(controller.history.launchCount == 0)

        // Unlock store and confirm original history recovers intact.
        store.setUnreadable(false, for: .reviewPromptHistory)
        #expect(controller.eligibility() == .eligible)
        #expect(controller.history.launchCount == 4)
        #expect(controller.requestReviewIfEligible() == true)

        // If store becomes unreadable right before consumption, consumePendingPrompt fails closed.
        let promptID = try #require(controller.pendingPromptID)
        store.setUnreadable(true, for: .reviewPromptHistory)
        #expect(controller.consumePendingPrompt(id: promptID) == false)
        #expect(controller.history.promptDates.isEmpty)
    }

    @Test("scene transition gate survives iOS .inactive dips and cancels on .background")
    func sceneTransitionDriverAndGate() async {
        let gate = ReviewPresentationGate()
        #expect(gate.shouldCancelPendingPrompt(on: .active) == false)
        #expect(gate.shouldCancelPendingPrompt(on: .inactive) == false)
        #expect(gate.shouldCancelPendingPrompt(on: .background) == true)
        #expect(gate.shouldSchedulePresentation(promptID: UUID(), phase: .active) == true)
        #expect(gate.shouldSchedulePresentation(promptID: UUID(), phase: .inactive) == false)

        let store = InMemoryKeyValueStore()
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .zero,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .milliseconds(10)
        )
        let phase = Mutex(ReviewScenePhase.inactive)
        let sleepCount = Mutex(0)
        let requestedCount = Mutex(0)

        let controller = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            isSupported: true,
            sleep: { _ in
                let call = sleepCount.withLock {
                    $0 += 1
                    return $0
                }
                // Dip to .inactive during first settle sleep, then settle on second.
                if call == 1 {
                    phase.withLock { $0 = .inactive }
                }
            }
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()

        let presented = await controller.presentPendingPromptWhenActive(
            currentPhase: { phase.withLock { $0 } },
            waitForActivation: {
                phase.withLock { $0 = .active }
                return true
            },
            requestReview: {
                requestedCount.withLock { $0 += 1 }
            }
        )

        #expect(presented == true)
        #expect(sleepCount.withLock { $0 } == 2)
        #expect(requestedCount.withLock { $0 } == 1)
        #expect(controller.history.promptDates.count == 1)

        // Transitioning to .background cancels pending prompt without consuming history.
        let controller2 = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: config,
            appVersion: { "1.0" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            isSupported: true,
            sleep: { _ in }
        )
        controller2.recordLaunch()
        controller2.recordLaunch()
        controller2.recordPositiveEvent()
        let cancelled = await controller2.presentPendingPromptWhenActive(
            currentPhase: { .inactive },
            waitForActivation: { false },
            requestReview: { Issue.record("Should not present when backgrounded") }
        )
        #expect(cancelled == false)
        #expect(controller2.hasPendingPrompt == false)
        #expect(controller2.history.promptDates.isEmpty)
    }

    @Test("session suppression, unsupported platforms, and reset behave cleanly")
    func sessionSuppressionUnsupportedAndReset() {
        let store = InMemoryKeyValueStore()
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .zero,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )

        let unsupported = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0" },
            isSupported: false
        )
        unsupported.recordLaunch()
        unsupported.recordLaunch()
        unsupported.recordPositiveEvent()
        #expect(unsupported.eligibility() == .unsupportedPlatform)
        #expect(unsupported.requestReviewIfEligible() == false)

        let supported = ReviewPromptController(
            store: store,
            configuration: config,
            appVersion: { "1.0" },
            isSupported: true
        )
        #expect(supported.requestReviewIfEligible() == true)
        supported.suppressForSession()
        #expect(supported.isSuppressedForSession == true)
        #expect(supported.hasPendingPrompt == false)
        #expect(supported.eligibility() == .suppressedForSession)

        supported.reset()
        #expect(supported.isSuppressedForSession == false)
        #expect(supported.history == ReviewPromptHistory())
        #expect(store.contains(.reviewPromptHistory) == false)
    }

    #if canImport(SwiftUI)
    @Test("reviewPrompt SwiftUI modifiers construct cleanly")
    @MainActor
    func swiftUIModifierConstructs() {
        let controller = ReviewPromptController(store: InMemoryKeyValueStore())
        _ = Text("App")
            .reviewPromptController(controller)
            .reviewPrompt(controller: controller)
    }
    #endif
}
