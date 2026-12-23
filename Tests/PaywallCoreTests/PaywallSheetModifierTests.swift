//
//  PaywallSheetModifierTests.swift
//  PaywallCoreTests
//

#if canImport(SwiftUI)
import Foundation
import Synchronization
import SwiftUI
import Testing

@testable import PaywallCore

@Suite("PaywallSheetModifier")
@MainActor
struct PaywallSheetModifierTests {
    @Test("PaywallSheetReasonItem uses reason as stable Identifiable id")
    func reasonItemIdentityAndEquality() {
        let first = PaywallSheetReasonItem(reason: "export_pdf")
        let duplicate = PaywallSheetReasonItem(reason: "export_pdf")
        let other = PaywallSheetReasonItem(reason: "unlimited_projects")
        let empty = PaywallSheetReasonItem(reason: "")

        #expect(first.id == "export_pdf")
        #expect(first == duplicate)
        #expect(first != other)
        #expect(empty.id == "")
    }

    @Test("reasonItemBinding reflects requestedReason, triggers dismiss once on nil, and handles edge cases")
    func reasonItemBindingSemantics() async throws {
        let refreshCalls = Mutex(0)
        let service = CountingSheetPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return .free
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let binding = PaywallSheetBindings.reasonItemBinding(for: controller)

        // Initially not presented.
        #expect(binding.wrappedValue == nil)

        // Presenting populates the item with stable reason identity.
        controller.request(reason: "pro_export")
        #expect(controller.isPresented == true)
        #expect(binding.wrappedValue == PaywallSheetReasonItem(reason: "pro_export"))
        #expect(binding.wrappedValue?.id == "pro_export")

        // Setting the same item is a no-op and does not trigger refresh.
        binding.wrappedValue = PaywallSheetReasonItem(reason: "pro_export")
        #expect(controller.requestedReason == "pro_export")
        #expect(refreshCalls.withLock { $0 } == 0)

        // Setting a different item updates requestedReason.
        binding.wrappedValue = PaywallSheetReasonItem(reason: "cloud_sync")
        #expect(controller.requestedReason == "cloud_sync")
        #expect(binding.wrappedValue == PaywallSheetReasonItem(reason: "cloud_sync"))

        // Empty-string reason still counts as presented and yields a non-nil item.
        controller.request(reason: "")
        #expect(controller.isPresented == true)
        #expect(binding.wrappedValue == PaywallSheetReasonItem(reason: ""))

        // Interactive dismissal (setting nil while presented) invokes controller.dismiss() and triggers refresh.
        binding.wrappedValue = nil
        #expect(controller.isPresented == false)
        #expect(controller.requestedReason == nil)
        #expect(binding.wrappedValue == nil)
        try await waitUntilSheetCondition { refreshCalls.withLock { $0 } == 1 }

        // Setting nil again while already dismissed does not trigger another dismiss refresh.
        binding.wrappedValue = nil
        try await Task.sleep(for: .milliseconds(20))
        #expect(refreshCalls.withLock { $0 } == 1)

        // Reset clears the item binding cleanly.
        controller.request(reason: "themes")
        #expect(binding.wrappedValue == PaywallSheetReasonItem(reason: "themes"))
        controller.reset()
        #expect(binding.wrappedValue == nil)
    }

    @Test("isPresentedBinding mirrors controller.isPresented and dismisses only when transitioning from presented")
    func isPresentedBindingSemantics() async throws {
        let refreshCalls = Mutex(0)
        let service = CountingSheetPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return .free
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let binding = PaywallSheetBindings.isPresentedBinding(for: controller)

        #expect(binding.wrappedValue == false)
        controller.request(reason: "upgrade")
        #expect(binding.wrappedValue == true)

        // Setting true while presented does not dismiss or refresh.
        binding.wrappedValue = true
        #expect(controller.isPresented == true)
        #expect(refreshCalls.withLock { $0 } == 0)

        // Setting false while presented invokes controller.dismiss() once.
        binding.wrappedValue = false
        #expect(controller.isPresented == false)
        try await waitUntilSheetCondition { refreshCalls.withLock { $0 } == 1 }

        // Setting false again while already dismissed is a no-op.
        binding.wrappedValue = false
        try await Task.sleep(for: .milliseconds(20))
        #expect(refreshCalls.withLock { $0 } == 1)
    }

    @Test("both () -> Content and (String) -> Content paywallSheet overloads resolve unambiguously")
    func overloadResolutionForTrailingAndExplicitClosures() {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        let flag = true

        // Existing 0-arg trailing closure shapes (must stay source-compatible).
        _ = Text("Root").paywallSheet(controller: controller) {
            Text("Unlock Pro")
        }
        _ = Text("Root").paywallSheet(controller: controller) {
            if flag {
                Text(controller.requestedReason ?? "Upgrade")
            } else {
                Text("Fallback")
            }
        }
        _ = Text("Root").paywallSheet(
            controller: controller,
            content: { Text("Explicit zero-arg") }
        )

        // New item-backed (String) -> Content trailing closure shapes.
        _ = Text("Root").paywallSheet(controller: controller) { reason in
            Text("Unlock: \(reason)")
        }
        _ = Text("Root").paywallSheet(controller: controller) {
            Text($0)
        }
        _ = Text("Root").paywallSheet(controller: controller) { _ in
            Text("Ignored reason")
        }
        _ = Text("Root").paywallSheet(controller: controller) { reason in
            if reason.isEmpty {
                Text("Unlock Pro")
            } else {
                Text("Unlock for \(reason)")
            }
        }
        _ = Text("Root").paywallSheet(
            controller: controller,
            content: { (reason: String) in Text(reason) }
        )

        // Old and updated README Quick Start patterns both compile cleanly.
        _ = Text("Root").paywallSheet(controller: controller) {
            OptionalReasonSheet(reason: controller.requestedReason)
        }
        _ = Text("Root").paywallSheet(controller: controller) { reason in
            NonOptionalReasonSheet(reason: reason)
        }
    }
}

private struct OptionalReasonSheet: View {
    let reason: String?
    var body: some View { Text(reason ?? "Upgrade") }
}

private struct NonOptionalReasonSheet: View {
    let reason: String
    var body: some View { Text(reason) }
}

@MainActor
private func waitUntilSheetCondition(
    timeout: Duration = .seconds(5),
    _ predicate: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !predicate() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for sheet condition")
        try await Task.sleep(for: .milliseconds(2))
    }
}

private struct CountingSheetPaywallService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot

    func customerInfo() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot { .free }
}
#endif
