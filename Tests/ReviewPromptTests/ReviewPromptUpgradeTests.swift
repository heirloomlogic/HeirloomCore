//
//  ReviewPromptUpgradeTests.swift
//  ReviewPromptTests
//
//  Tests active calendar day tracking, the canPresent readiness gate, the
//  durable isEnabled switch, public testing seams, prompt-date pruning order,
//  empty app version handling, macOS window phase mapping, and write-review URLs.
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import ReviewPrompt

#if os(macOS) && canImport(AppKit)
import AppKit
#endif
#if os(macOS) && canImport(AppKit) && canImport(SwiftUI)
import Observation
import SwiftUI
#endif

@Suite("ReviewPromptUpgrade")
@MainActor
struct ReviewPromptUpgradeTests {
    private nonisolated static let t0 = Date(timeIntervalSince1970: 1_700_000_000)  // 2023-11-14T22:13:20Z

    private static func permissiveConfiguration(
        minimumLaunchCount: Int = 2,
        minimumActiveDays: Int = 0,
        presentationDelay: Duration = .zero
    ) -> ReviewPromptConfiguration {
        ReviewPromptConfiguration(
            minimumLaunchCount: minimumLaunchCount,
            minimumActiveDays: minimumActiveDays,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .zero,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: presentationDelay
        )
    }

    // MARK: - Active days

    @Test("minimumActiveDays clamps to the retained window and relaxes minimumLaunchCount at two or more days")
    func activeDayConfigurationClamps() {
        let relaxed = ReviewPromptConfiguration(minimumLaunchCount: 0, minimumActiveDays: 2)
        #expect(relaxed.minimumLaunchCount == 0)
        #expect(relaxed.minimumActiveDays == 2)

        let negativeLaunches = ReviewPromptConfiguration(minimumLaunchCount: -3, minimumActiveDays: 3)
        #expect(negativeLaunches.minimumLaunchCount == 0)

        let oneDay = ReviewPromptConfiguration(minimumLaunchCount: 1, minimumActiveDays: 1)
        #expect(oneDay.minimumLaunchCount == 2)

        #expect(ReviewPromptConfiguration(minimumActiveDays: -5).minimumActiveDays == 0)
        #expect(
            ReviewPromptConfiguration(minimumActiveDays: 1_000).minimumActiveDays
                == ReviewPromptHistory.maxRetainedActiveDays
        )
        #expect(ReviewPromptConfiguration.default.minimumActiveDays == 0)
        #expect(ReviewPromptConfiguration.default.minimumLaunchCount == 3)
    }

    @Test("recordActiveDay writes once per local calendar day and gates eligibility on distinct days")
    func recordActiveDayDeduplicatesAndGatesEligibility() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let plusTwo = try #require(TimeZone(secondsFromGMT: 7_200))
        let store = CountingKeyValueStore()
        let clock = Mutex(Self.t0)
        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(minimumLaunchCount: 1, minimumActiveDays: 2),
            appVersion: { "1.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )

        controller.recordLaunch()
        controller.recordPositiveEvent()
        #expect(controller.eligibility() == .insufficientActiveDays(current: 0, required: 2))

        let writesBefore = store.setCount
        #expect(controller.recordActiveDay(in: utc) == true)
        #expect(store.setCount == writesBefore + 1)
        #expect(controller.history.activeDays == ["2023-11-14"])
        #expect(controller.eligibility() == .insufficientActiveDays(current: 1, required: 2))

        // Same UTC day again (an hour later): no new day, no store write.
        clock.withLock { $0 = Self.t0.addingTimeInterval(3_600) }
        #expect(controller.recordActiveDay(in: utc) == false)
        #expect(store.setCount == writesBefore + 1)

        // The same instant is already the next day in UTC+2.
        #expect(controller.recordActiveDay(in: plusTwo) == true)
        #expect(controller.history.activeDays == ["2023-11-14", "2023-11-15"])
        #expect(controller.history.launchCount == 1)
        #expect(controller.eligibility() == .eligible)

        let reloaded = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(minimumLaunchCount: 1, minimumActiveDays: 2),
            appVersion: { "1.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        #expect(reloaded.history.activeDays == ["2023-11-14", "2023-11-15"])
    }

    @Test("activeDays are normalized, bounded to the newest days, and decode forward-compatibly")
    func activeDaysNormalizationAndDecoding() throws {
        let normalized = ReviewPromptHistory(
            activeDays: ["2023-11-15", "junk", "2023-11-14", "2023-11-15", "2023-13-01", "2023-11-1"]
        )
        #expect(normalized.activeDays == ["2023-11-14", "2023-11-15"])

        let forty = (1...40).map { day in
            ReviewPromptHistory.dayStamp(
                for: Self.t0.addingTimeInterval(TimeInterval(day) * 86_400),
                in: TimeZone(secondsFromGMT: 0) ?? .current
            )
        }
        let bounded = ReviewPromptHistory(activeDays: forty.reversed())
        #expect(bounded.activeDays.count == ReviewPromptHistory.maxRetainedActiveDays)
        #expect(bounded.activeDays == Array(forty.suffix(ReviewPromptHistory.maxRetainedActiveDays)))

        let legacyJSON = Data(#"{"launchCount":3,"positiveEventCount":1}"#.utf8)
        let legacy = try JSONDecoder().decode(ReviewPromptHistory.self, from: legacyJSON)
        #expect(legacy.activeDays.isEmpty)
        #expect(legacy.launchCount == 3)

        let messyJSON = Data(#"{"activeDays":["2024-01-02","bad","2024-01-01","2024-01-02"]}"#.utf8)
        let messy = try JSONDecoder().decode(ReviewPromptHistory.self, from: messyJSON)
        #expect(messy.activeDays == ["2024-01-01", "2024-01-02"])

        let roundTripped = try JSONDecoder().decode(
            ReviewPromptHistory.self,
            from: JSONEncoder().encode(messy)
        )
        #expect(roundTripped == messy)
    }

    @Test("recordActiveDay ignores a rolled-back day older than a full retained window")
    func recordActiveDayIgnoresDaysOutsideWindow() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let full = (1...ReviewPromptHistory.maxRetainedActiveDays).map { day in
            ReviewPromptHistory.dayStamp(for: Self.t0.addingTimeInterval(TimeInterval(day) * 86_400), in: utc)
        }
        let store = CountingKeyValueStore()
        store.setValue(ReviewPromptHistory(activeDays: full), for: .reviewPromptHistory)
        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(),
            now: { Self.t0 },
            isSupported: true
        )
        let writesBefore = store.setCount
        #expect(controller.recordActiveDay(in: utc) == false)
        #expect(store.setCount == writesBefore)
        #expect(controller.history.activeDays == full)
    }

    @Test("recordActiveDay fails closed while unreadable or unwritable and recovers without clobbering")
    func recordActiveDayFailsClosed() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let store = CountingKeyValueStore()
        store.setValue(ReviewPromptHistory(launchCount: 4, firstLaunchAt: Self.t0), for: .reviewPromptHistory)
        store.setUnreadable(true, for: .reviewPromptHistory)

        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(),
            now: { Self.t0 },
            isSupported: true
        )
        let writesWhileUnreadable = store.setCount
        #expect(controller.recordActiveDay(in: utc) == false)
        #expect(controller.history.activeDays.isEmpty)
        #expect(store.setCount == writesWhileUnreadable)

        store.setUnreadable(false, for: .reviewPromptHistory)
        #expect(controller.recordActiveDay(in: utc) == true)
        #expect(controller.history.launchCount == 4)
        #expect(store.backing.value(.reviewPromptHistory)?.activeDays == ["2023-11-14"])
        #expect(store.backing.value(.reviewPromptHistory)?.launchCount == 4)

        // A failed write leaves the day unrecorded so the next call retries.
        let unwritable = CountingKeyValueStore()
        let retrying = ReviewPromptController(
            store: unwritable,
            configuration: Self.permissiveConfiguration(),
            now: { Self.t0 },
            isSupported: true
        )
        unwritable.setWritesEnabled(false)
        #expect(retrying.recordActiveDay(in: utc) == false)
        #expect(retrying.history.activeDays.isEmpty)
        unwritable.setWritesEnabled(true)
        #expect(retrying.recordActiveDay(in: utc) == true)
        #expect(unwritable.backing.value(.reviewPromptHistory)?.activeDays == ["2023-11-14"])
    }

    // MARK: - Prompt history

    @Test("recordPrompt sorts prompt dates before pruning so the newest dates survive")
    func recordPromptSortsBeforePruning() {
        let limit = ReviewPromptHistory.maxRetainedPromptDates
        let newestFirst = (0..<limit).map { Self.t0.addingTimeInterval(-TimeInterval($0) * 3_600) }
        var history = ReviewPromptHistory(promptDates: newestFirst)
        let now = Self.t0.addingTimeInterval(3_600)

        history.recordPrompt(at: now, appVersion: "1.0")

        #expect(history.promptDates.count == limit)
        #expect(history.promptDates == history.promptDates.sorted())
        #expect(history.promptDates.last == now)
        #expect(history.promptDates.contains(Self.t0))
        #expect(!history.promptDates.contains(newestFirst[limit - 1]))
    }

    @Test("empty app version skips the per-version gate but keeps cooldown and annual cap")
    func emptyAppVersionKeepsCooldownAndCap() {
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 2,
            minimumPositiveEvents: 1,
            minimumTimeSinceFirstLaunch: .zero,
            cooldown: .seconds(10 * 86_400),
            maxPromptsPerYear: 3,
            promptOncePerVersion: true,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )
        let clock = Mutex(Self.t0)
        let controller = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: config,
            appVersion: { "  \n" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent(requestReviewIfEligible: true)
        #expect(controller.presentPendingPrompt(requestReview: {}) == true)
        #expect(controller.history.lastPromptedVersion == nil)

        controller.recordPositiveEvent()
        if case .inCooldown = controller.eligibility() {
        } else {
            Issue.record("Expected inCooldown with empty app version, got \(controller.eligibility())")
        }
        clock.withLock { $0 = Self.t0.addingTimeInterval(11 * 86_400) }
        #expect(controller.eligibility() == .eligible)
    }

    // MARK: - Enablement and seams

    @Test("isEnabled is durable across reset, cancels a queued prompt, and ranks after platform support")
    func isEnabledSwitch() {
        let store = InMemoryKeyValueStore()
        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isEnabled: false,
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()
        #expect(controller.history.launchCount == 2)
        #expect(controller.eligibility() == .disabled)
        #expect(controller.requestReviewIfEligible() == false)

        controller.isEnabled = true
        #expect(controller.requestReviewIfEligible() == true)
        controller.isEnabled = false
        #expect(controller.hasPendingPrompt == false)

        controller.reset()
        #expect(controller.isEnabled == false)
        #expect(controller.eligibility() == .disabled)

        let unsupported = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            isEnabled: false,
            isSupported: false
        )
        #expect(unsupported.eligibility() == .unsupportedPlatform)
    }

    @Test("presentPendingPrompt consumes a queued prompt, persists it, and honors canPresent")
    func presentPendingPromptSeam() {
        let store = InMemoryKeyValueStore()
        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isSupported: true
        )
        var requests = 0

        #expect(controller.presentPendingPrompt(requestReview: { requests += 1 }) == false)
        #expect(requests == 0)

        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent(requestReviewIfEligible: true)
        #expect(controller.presentPendingPrompt(canPresent: { false }, requestReview: { requests += 1 }) == false)
        #expect(requests == 0)
        #expect(controller.hasPendingPrompt == false)
        #expect(controller.history.promptDates.isEmpty)

        controller.requestReviewIfEligible()
        #expect(controller.presentPendingPrompt { requests += 1 } == true)
        #expect(requests == 1)
        #expect(controller.hasPendingPrompt == false)
        #expect(controller.history.promptDates == [Self.t0])
        #expect(controller.history.lastPromptedVersion == "1.0")
        #expect(store.value(.reviewPromptHistory)?.promptDates == [Self.t0])
    }

    @Test("scheduled presentation re-checks canPresent after the settle delay without consuming quota")
    func scheduledPresentationRechecksCanPresent() async throws {
        let ready = Mutex(true)
        let sleeps = Mutex(0)
        let controller = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: Self.permissiveConfiguration(presentationDelay: .milliseconds(600)),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isSupported: true,
            sleep: { _ in
                sleeps.withLock { $0 += 1 }
                ready.withLock { $0 = false }
            }
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent(requestReviewIfEligible: true)
        var requests = 0

        // A modal opens during the settle delay.
        let promptID = try #require(controller.pendingPromptID)
        let blocked = await controller.presentScheduledPrompt(
            id: promptID,
            phaseAfterDelay: { .active },
            canPresent: { ready.withLock { $0 } },
            requestReview: { requests += 1 }
        )
        #expect(blocked == false)
        #expect(sleeps.withLock { $0 } == 1)
        #expect(requests == 0)
        #expect(controller.hasPendingPrompt == false)
        #expect(controller.history.promptDates.isEmpty)

        // Not ready when scheduling: skipped before sleeping.
        controller.requestReviewIfEligible()
        let skippedID = try #require(controller.pendingPromptID)
        let skipped = await controller.presentScheduledPrompt(
            id: skippedID,
            phaseAfterDelay: { .active },
            canPresent: { false },
            requestReview: { requests += 1 }
        )
        #expect(skipped == false)
        #expect(sleeps.withLock { $0 } == 1)
        #expect(controller.hasPendingPrompt == false)

        // Imperative path re-checks canPresent after its delay too.
        ready.withLock { $0 = true }
        let imperative = await controller.presentPendingPromptWhenActive(
            currentPhase: { .active },
            waitForActivation: { true },
            canPresent: { ready.withLock { $0 } },
            requestReview: { requests += 1 }
        )
        #expect(imperative == false)
        #expect(requests == 0)
        #expect(controller.history.promptDates.isEmpty)

        // Ready throughout: presents once and records the prompt.
        let alwaysReady = await controller.presentPendingPromptWhenActive(
            currentPhase: { .active },
            waitForActivation: { true },
            canPresent: { true },
            requestReview: { requests += 1 }
        )
        #expect(alwaysReady == true)
        #expect(requests == 1)
        #expect(controller.history.promptDates == [Self.t0])
    }

    // MARK: - URLs

    @Test("writeReviewURL trims, strips an id prefix, and rejects non-numeric App Store IDs")
    func writeReviewURLValidation() throws {
        let expected = try #require(URL(string: "https://apps.apple.com/app/id1234567890?action=write-review"))
        #expect(ReviewPromptURL.writeReviewURL(appID: "1234567890") == expected)
        #expect(ReviewPromptURL.writeReviewURL(appID: " id1234567890 \n") == expected)
        #expect(ReviewPromptURL.writeReviewURL(appID: "ID1234567890") == expected)

        for invalid in ["", "   ", "id", "12a4", "-123", "12 34", "\u{FF11}\u{FF12}", "id id123", "123.4"] {
            #expect(ReviewPromptURL.writeReviewURL(appID: invalid) == nil, "Expected nil for \(invalid)")
        }
    }

    // MARK: - macOS window phase

    #if os(macOS) && canImport(AppKit)
    @Test("macOS phase maps window visibility and app activity, skipping NSApp when there is no window")
    func macOSWindowPhaseMapping() async {
        var appActiveQueries = 0
        let phaseWithoutWindow = ReviewPromptController.macScenePhase(isWindowVisible: nil) {
            appActiveQueries += 1
            return true
        }
        #expect(phaseWithoutWindow == .background)
        #expect(ReviewPromptController.macScenePhase(isWindowVisible: false) { true } == .background)
        #expect(appActiveQueries == 0)
        #expect(ReviewPromptController.macScenePhase(isWindowVisible: true) { false } == .inactive)
        #expect(ReviewPromptController.macScenePhase(isWindowVisible: true) { true } == .active)

        let controller = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: Self.permissiveConfiguration(),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent()
        let presented = await controller.requestReviewIfEligible(in: NSViewController())
        #expect(presented == false)
        #expect(controller.hasPendingPrompt == false)
        #expect(controller.history.promptDates.isEmpty)
    }
    #endif

    #if os(macOS) && canImport(AppKit) && canImport(SwiftUI)
    @Test("reviewPrompt modifier re-evaluates an updated canPresent closure after presentationDelay")
    func modifierUsesLatestCanPresentAfterDelay() async throws {
        _ = NSApplication.shared
        let sleepGate = ModifierSleepGate()
        let model = ModifierTestHostModel()
        let evaluatedSheetStates = Mutex<[Bool]>([])
        let renderedSheetStates = Mutex<[Bool]>([])

        let controller = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: Self.permissiveConfiguration(presentationDelay: .milliseconds(600)),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isSupported: true,
            sleep: { _ in
                try await sleepGate.wait()
            }
        )
        controller.recordLaunch()
        controller.recordLaunch()
        controller.recordPositiveEvent(requestReviewIfEligible: true)
        let originalPromptID = try #require(controller.pendingPromptID)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(
            rootView: ModifierTestParentView(
                model: model,
                controller: controller,
                onChildBody: { isSheetOpen in
                    renderedSheetStates.withLock { $0.append(isSheetOpen) }
                },
                onCanPresent: { isSheetOpen in
                    evaluatedSheetStates.withLock { $0.append(isSheetOpen) }
                }
            )
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        let enteredDelay = await Self.pumpHostingView(hostingView) {
            sleepGate.isEntered
        }
        try #require(enteredDelay, "Expected .reviewPrompt task to enter presentationDelay")
        #expect(controller.pendingPromptID == originalPromptID)
        #expect(controller.history.promptDates.isEmpty)
        #expect(evaluatedSheetStates.withLock { $0 } == [false])

        // Flip a value-captured flag during presentationDelay with unchanged promptID and scenePhase.
        model.isSheetOpen = true
        let rerendered = await Self.pumpHostingView(hostingView) {
            renderedSheetStates.withLock { $0.last == true }
        }
        try #require(rerendered, "Expected host view to re-render with isSheetOpen == true")
        hostingView.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(10))
        #expect(controller.pendingPromptID == originalPromptID)

        sleepGate.release()
        let settled = await Self.pumpHostingView(hostingView) {
            !controller.hasPendingPrompt
        }
        try #require(settled, "Expected pending prompt to settle after presentationDelay")

        #expect(evaluatedSheetStates.withLock { $0 } == [false, true])
        #expect(controller.hasPendingPrompt == false)
        #expect(controller.history.promptDates.isEmpty)
    }

    private static func pumpHostingView(
        _ hostingView: NSView,
        maxAttempts: Int = 100,
        until condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<maxAttempts {
            hostingView.layoutSubtreeIfNeeded()
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        hostingView.layoutSubtreeIfNeeded()
        return condition()
    }
    #endif

    @Test("recordActiveDay initializes firstLaunchAt so active-day-only apps become eligible after default age gate")
    func recordActiveDayInitializesFirstLaunchAt() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let clock = Mutex(Self.t0)
        let config = ReviewPromptConfiguration(
            minimumLaunchCount: 0,
            minimumActiveDays: 2,
            minimumPositiveEvents: 1,
            cooldown: .zero,
            paywallCooldown: .zero,
            errorCooldown: .zero,
            presentationDelay: .zero
        )
        let controller = ReviewPromptController(
            store: InMemoryKeyValueStore(),
            configuration: config,
            appVersion: { "1.0" },
            now: { clock.withLock { $0 } },
            isSupported: true
        )

        #expect(controller.recordActiveDay(in: utc) == true)
        #expect(controller.history.firstLaunchAt == Self.t0)
        controller.recordPositiveEvent()
        #expect(controller.eligibility() == .insufficientActiveDays(current: 1, required: 2))

        // Day 2: meets active-day count, still waiting on default 3-day age gate.
        clock.withLock { $0 = Self.t0.addingTimeInterval(86_400) }
        #expect(controller.recordActiveDay(in: utc) == true)
        #expect(controller.history.firstLaunchAt == Self.t0)
        if case .insufficientTimeSinceFirstLaunch = controller.eligibility() {
        } else {
            Issue.record("Expected insufficientTimeSinceFirstLaunch, got \(controller.eligibility())")
        }

        // Day 4: eligible without ever calling recordLaunch().
        clock.withLock { $0 = Self.t0.addingTimeInterval(3 * 86_400 + 1) }
        #expect(controller.eligibility() == .eligible)
    }

    @Test("recordLaunch and recordPositiveEvent stay transactional when store rejects writes")
    func recordLaunchAndPositiveEventAreTransactional() {
        let store = CountingKeyValueStore()
        let controller = ReviewPromptController(
            store: store,
            configuration: Self.permissiveConfiguration(),
            appVersion: { "1.0" },
            now: { Self.t0 },
            isSupported: true
        )
        controller.recordLaunch()
        controller.recordLaunch()
        #expect(controller.history.launchCount == 2)
        #expect(controller.history.positiveEventCount == 0)

        store.setWritesEnabled(false)
        controller.recordLaunch()
        #expect(controller.history.launchCount == 2)
        let queuedWhileUnwritable = controller.recordPositiveEvent(requestReviewIfEligible: true)
        #expect(queuedWhileUnwritable == false)
        #expect(controller.history.positiveEventCount == 0)
        #expect(controller.history.positiveEventsSinceLastPrompt == 0)
        #expect(controller.hasPendingPrompt == false)

        store.setWritesEnabled(true)
        controller.recordLaunch()
        #expect(controller.history.launchCount == 3)
        #expect(controller.recordPositiveEvent(requestReviewIfEligible: true) == true)
        #expect(controller.history.positiveEventCount == 1)
        #expect(controller.history.positiveEventsSinceLastPrompt == 1)
        #expect(controller.hasPendingPrompt == true)
    }
}

/// Wraps an in-memory store, counting writes and optionally refusing them.
private final class CountingKeyValueStore: KeyValueStore {
    let backing = InMemoryKeyValueStore()
    private let state = Mutex((setCount: 0, writesEnabled: true))

    var setCount: Int { state.withLock { $0.setCount } }

    func setWritesEnabled(_ enabled: Bool) {
        state.withLock { $0.writesEnabled = enabled }
    }

    func setUnreadable<Value>(_ unreadable: Bool, for key: KVKey<Value>) {
        backing.setUnreadable(unreadable, for: key)
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        let enabled = state.withLock { state -> Bool in
            state.setCount += 1
            return state.writesEnabled
        }
        guard enabled else { return false }
        return backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        guard state.withLock({ $0.writesEnabled }) else { return false }
        return backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        backing.contains(key)
    }
}

#if os(macOS) && canImport(AppKit) && canImport(SwiftUI)
@Observable
@MainActor
private final class ModifierTestHostModel {
    var isSheetOpen = false
}

private struct ModifierTestParentView: View {
    let model: ModifierTestHostModel
    let controller: ReviewPromptController
    let onChildBody: @MainActor (Bool) -> Void
    let onCanPresent: @MainActor (Bool) -> Void

    var body: some View {
        ModifierTestChildView(
            controller: controller,
            isSheetOpen: model.isSheetOpen,
            onBody: onChildBody,
            onCanPresent: onCanPresent
        )
        .environment(\.scenePhase, .active)
    }
}

private struct ModifierTestChildView: View {
    let controller: ReviewPromptController
    let isSheetOpen: Bool
    let onBody: @MainActor (Bool) -> Void
    let onCanPresent: @MainActor (Bool) -> Void

    var body: some View {
        let _ = onBody(isSheetOpen)
        Text("Content")
            .reviewPrompt(controller: controller) {
                onCanPresent(isSheetOpen)
                return !isSheetOpen
            }
    }
}

private final class ModifierSleepGate: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, any Error>?
        var hasEntered = false
        var released = false
    }

    private let state = Mutex(State())

    var isEntered: Bool { state.withLock { $0.hasEntered } }

    func wait() async throws {
        let alreadyReleased = state.withLock { state -> Bool in
            state.hasEntered = true
            return state.released
        }
        if alreadyReleased { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumeImmediately: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if state.released {
                        return .success(())
                    }
                    state.continuation = continuation
                    return nil
                }
                if let resumeImmediately {
                    continuation.resume(with: resumeImmediately)
                }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            state.released = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }
}
#endif
