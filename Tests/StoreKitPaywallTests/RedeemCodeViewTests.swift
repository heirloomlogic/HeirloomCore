//
//  RedeemCodeViewTests.swift
//  StoreKitPaywallTests
//
//  Verifies SwiftUI RedeemCodeButton, .redeemCodeSheet routing and completion
//  semantics, deferred binding resets, and imperative platform presentation
//  helpers.
//

#if canImport(StoreKit) && canImport(SwiftUI)
import Foundation
import PaywallCore
import StoreKit
import SwiftUI
import Synchronization
import Testing

@testable import StoreKitPaywall

#if os(macOS) && canImport(AppKit)
import AppKit
#endif

@Suite("RedeemCodeViews")
@MainActor
struct RedeemCodeViewTests {
    @Test("RedeemCodeButton and redeemCodeSheet modifier construct cleanly across all overloads")
    func viewsConstruct() {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })

        #if os(iOS) || os(macOS) || os(visionOS)
        #expect(RedeemCodeButton<Text>.isSupported == true)
        #expect(PaywallController.isRedeemCodeSupported == true)
        #else
        #expect(RedeemCodeButton<Text>.isSupported == false)
        #expect(PaywallController.isRedeemCodeSupported == false)
        #endif

        var isPresented = false
        let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
        let titleResource = LocalizedStringResource("Redeem Offer")

        _ = RedeemCodeButton(controller: controller)
        _ = RedeemCodeButton("Redeem Offer", controller: controller, appID: "123", code: "PROMO")
        _ = RedeemCodeButton(titleResource, controller: controller, isPresented: binding)
        _ = RedeemCodeButton(
            controller: controller,
            isPresented: binding,
            appID: "123",
            productIDs: ["com.example.pro"],
            onCompletion: { _ in },
            label: {
                Label("Redeem", systemImage: "giftcard")
            }
        )
        _ = Text("Settings").redeemCodeSheet(
            isPresented: binding,
            controller: controller,
            appID: "123",
            code: "PROMO",
            productIDs: ["com.example.pro"],
            onCompletion: { _ in },
            shouldFinishTransaction: { $0 == "com.example.pro" }
        )

        // Trailing-closure calls bind onCompletion directly to RedeemCodeOutcome (SE-0286).
        _ = Text("Settings").redeemCodeSheet(isPresented: binding, controller: controller) { outcome in
            if case .cancelled = outcome {}
        }
        _ = Text("Settings").redeemCodeSheet(
            isPresented: binding,
            controller: controller,
            productIDs: ["com.example.pro"]
        ) { outcome in
            if case .redeemed(let id) = outcome { _ = id }
        }
        _ = RedeemCodeButton("Redeem Offer", controller: controller) { outcome in
            if case .cancelled = outcome {}
        }
        _ = RedeemCodeButton(titleResource, controller: controller) { outcome in
            if case .cancelled = outcome {}
        }
        _ = RedeemCodeButton(controller: controller) { outcome in
            if case .cancelled = outcome {}
        }
        _ = RedeemCodeButton(controller: controller) {
            Label("Redeem", systemImage: "giftcard")
        }
    }

    @Test("RedeemCodeButton disables while controller is loading or redeeming a code")
    func buttonDisablesWhenBusy() async {
        let gate = ViewTestGate()
        let service = GatedPaywallService(gate: gate)
        let controller = PaywallController(service: service, openURL: { _ in })

        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == false)

        let token = controller.beginRedeemingCode()
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == true)
        controller.endRedeemingCode(token)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == false)

        let refreshTask = Task {
            await controller.refresh()
        }
        await gate.waitUntilParked()
        #expect(controller.isLoading == true)
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == true)

        await gate.release()
        await refreshTask.value
        #expect(RedeemCodeButton<Text>.isDisabled(for: controller) == false)
    }

    @Test("routing uses native sheet on iOS/macOS/visionOS unless a non-empty pre-filled code is supplied")
    func routingModeSelection() {
        #if os(iOS) || os(macOS) || os(visionOS)
        #expect(RedeemCodeSheetRouting.mode(for: nil) == .nativeSheet)
        #expect(RedeemCodeSheetRouting.mode(for: "") == .nativeSheet)
        #expect(RedeemCodeSheetRouting.mode(for: " \n\t ") == .nativeSheet)
        #expect(RedeemCodeSheetRouting.mode(for: " SAVE50 ") == .externalURLHandoff(code: "SAVE50"))
        #else
        #expect(RedeemCodeSheetRouting.mode(for: nil) == .unsupportedPlatform)
        #expect(RedeemCodeSheetRouting.mode(for: "SAVE50") == .unsupportedPlatform)
        #endif
    }

    @Test("nativeSheetBinding isolates native sheet presentation when pre-filled code changes dynamically")
    func nativeSheetBindingPreservesExternalHandoff() {
        var isPresented = true
        let source = Binding(get: { isPresented }, set: { isPresented = $0 })

        let nativeBinding = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: source,
            code: nil
        )
        #expect(nativeBinding.wrappedValue == true)
        nativeBinding.wrappedValue = false
        #expect(isPresented == false)

        let whitespaceBinding = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: source,
            code: " \n\t "
        )
        whitespaceBinding.wrappedValue = true
        #expect(isPresented == true)
        #expect(whitespaceBinding.wrappedValue == true)

        // Non-empty pre-filled code keeps native binding false and ignores writes.
        let prefilledBinding = RedeemCodeSheetCoordinator.nativeSheetBinding(
            isPresented: source,
            code: "SAVE50"
        )
        #expect(prefilledBinding.wrappedValue == false)
        prefilledBinding.wrappedValue = false
        #expect(isPresented == true)
        prefilledBinding.wrappedValue = true
        #expect(isPresented == true)
    }

    @Test("RedeemCodeSheetModifier keeps a single structural branch across nil and non-empty code")
    func modifierPreservesStructuralIdentityAcrossCodeChanges() {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })
        var isPresented = false
        let binding = Binding(get: { isPresented }, set: { isPresented = $0 })

        let nilCodeView = Text("Settings").redeemCodeSheet(
            isPresented: binding,
            controller: controller,
            code: nil
        )
        let prefilledView = Text("Settings").redeemCodeSheet(
            isPresented: binding,
            controller: controller,
            code: "SAVE50"
        )

        #expect(String(reflecting: type(of: nilCodeView)) == String(reflecting: type(of: prefilledView)))
        #if os(iOS) || os(macOS) || os(visionOS)
        let bodyTypeName = String(reflecting: RedeemCodeSheetModifier.Body.self)
        #expect(!bodyTypeName.hasPrefix("SwiftUICore._ConditionalContent"))
        #expect(!bodyTypeName.hasPrefix("_ConditionalContent"))
        #endif
    }

    @Test("native legacy completion skips refresh on cancellation and refreshes on success or failure")
    func nativeLegacyCompletionSemantics() async {
        let refreshCalls = Mutex(0)
        let service = CountingViewPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return EntitlementSnapshot(isPro: true)
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let presentationState = RedemptionPresentationState()

        // 1. Cancellation skips refresh and clears isRedeemingCode before callback.
        presentationState.begin(on: controller)
        var cancelOutcome: RedeemCodeOutcome?
        var sawRedeemingOnCancel: Bool?
        RedeemCodeSheetCoordinator.handleLegacyCompletion(
            .failure(StoreKitError.userCancelled),
            controller: controller,
            presentationState: presentationState,
            onCompletion: { outcome in
                sawRedeemingOnCancel = controller.isRedeemingCode
                cancelOutcome = outcome
            }
        )
        #expect(refreshCalls.withLock { $0 } == 0)
        #expect(sawRedeemingOnCancel == false)
        #expect(controller.isRedeemingCode == false)
        if case .cancelled = cancelOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(String(describing: cancelOutcome))")
        }

        // 2. Success refreshes entitlements and delivers .redeemed(productID: nil).
        presentationState.begin(on: controller)
        var successOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.handleLegacyCompletion(
            .success(()),
            controller: controller,
            presentationState: presentationState,
            onCompletion: { successOutcome = $0 }
        )
        for _ in 0..<200 where successOutcome == nil {
            await Task.yield()
        }
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isRedeemingCode == false)
        if case .redeemed(let productID) = successOutcome {
            #expect(productID == nil)
        } else {
            Issue.record("Expected .redeemed(productID: nil), got \(String(describing: successOutcome))")
        }

        // 3. Genuine failure refreshes entitlements and delivers .failed.
        presentationState.begin(on: controller)
        var failureOutcome: RedeemCodeOutcome?
        RedeemCodeSheetCoordinator.handleLegacyCompletion(
            .failure(StoreKitError.unknown),
            controller: controller,
            presentationState: presentationState,
            onCompletion: { failureOutcome = $0 }
        )
        for _ in 0..<200 where failureOutcome == nil {
            await Task.yield()
        }
        #expect(refreshCalls.withLock { $0 } == 2)
        if case .failed(let error) = failureOutcome {
            #expect(error is StoreKitError)
        } else {
            Issue.record("Expected .failed, got \(String(describing: failureOutcome))")
        }
    }

    @Test("native OS 27 verified handler checks productID policy before finishing transaction")
    func nativeVerifiedCompletionChecksPolicy() async {
        let refreshCalls = Mutex(0)
        let service = CountingViewPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return EntitlementSnapshot(isPro: true)
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let presentationState = RedemptionPresentationState()
        let policy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: ["com.example.pro"],
            environmentService: nil,
            controller: controller
        )

        // 1. Configured product finishes transaction and refreshes.
        let allowedFinished = Mutex(false)
        var allowedOutcome: RedeemCodeOutcome?
        presentationState.begin(on: controller)
        RedeemCodeSheetCoordinator.handleVerifiedTransaction(
            productID: "com.example.pro",
            finish: { allowedFinished.withLock { $0 = true } },
            policy: policy,
            controller: controller,
            presentationState: presentationState,
            onCompletion: { allowedOutcome = $0 }
        )
        for _ in 0..<200 where allowedOutcome == nil {
            await Task.yield()
        }
        #expect(allowedFinished.withLock { $0 } == true)
        #expect(refreshCalls.withLock { $0 } == 1)
        if case .redeemed(let productID) = allowedOutcome {
            #expect(productID == "com.example.pro")
        } else {
            Issue.record("Expected .redeemed(productID: com.example.pro), got \(String(describing: allowedOutcome))")
        }

        // 2. Unrelated product skips finish() but still refreshes and reports productID.
        let unrelatedFinished = Mutex(false)
        var unrelatedOutcome: RedeemCodeOutcome?
        presentationState.begin(on: controller)
        RedeemCodeSheetCoordinator.handleVerifiedTransaction(
            productID: "com.example.other",
            finish: { unrelatedFinished.withLock { $0 = true } },
            policy: policy,
            controller: controller,
            presentationState: presentationState,
            onCompletion: { unrelatedOutcome = $0 }
        )
        for _ in 0..<200 where unrelatedOutcome == nil {
            await Task.yield()
        }
        #expect(unrelatedFinished.withLock { $0 } == false)
        #expect(refreshCalls.withLock { $0 } == 2)
        if case .redeemed(let productID) = unrelatedOutcome {
            #expect(productID == "com.example.other")
        } else {
            Issue.record(
                "Expected .redeemed(productID: com.example.other), got \(String(describing: unrelatedOutcome))"
            )
        }

        // 3. Unverified transaction refreshes entitlements and surfaces .failed.
        struct VerificationFailure: Error {}
        var unverifiedOutcome: RedeemCodeOutcome?
        presentationState.begin(on: controller)
        RedeemCodeSheetCoordinator.handleUnverifiedTransaction(
            error: VerificationFailure(),
            controller: controller,
            presentationState: presentationState,
            onCompletion: { unverifiedOutcome = $0 }
        )
        for _ in 0..<200 where unverifiedOutcome == nil {
            await Task.yield()
        }
        #expect(refreshCalls.withLock { $0 } == 3)
        #expect(controller.isRedeemingCode == false)
        if case .failed(let error) = unverifiedOutcome {
            #expect(error is VerificationFailure)
        } else {
            Issue.record("Expected .failed(VerificationFailure), got \(String(describing: unverifiedOutcome))")
        }

        // 4. Presentation state releases previous controller when swapped and on deinit.
        let otherController = PaywallController(service: MockPaywallService(), openURL: { _ in })
        presentationState.begin(on: controller)
        #expect(controller.isRedeemingCode == true)
        presentationState.begin(on: otherController)
        #expect(controller.isRedeemingCode == false)
        #expect(otherController.isRedeemingCode == true)
        presentationState.end()
        #expect(otherController.isRedeemingCode == false)

        do {
            let scopedState = RedemptionPresentationState()
            scopedState.begin(on: otherController)
            #expect(otherController.isRedeemingCode == true)
        }
        for _ in 0..<200 where otherController.isRedeemingCode {
            await Task.yield()
        }
        #expect(otherController.isRedeemingCode == false)
    }

    @Test("external URL handoff and unsupported triggers defer binding reset asynchronously")
    func deferredBindingResetAndURLFailure() async throws {
        let expectedURL = try #require(
            URL(string: "https://apps.apple.com/redeem?ctx=offercodes&id=123&code=PROMO")
        )

        // 1. Custom URL opener failing does not mutate isPresented synchronously and does not arm pending state.
        do {
            var isPresented = true
            let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
            let controller = PaywallController(service: MockPaywallService(), openURL: { _ in false })
            var receivedOutcome: RedeemCodeOutcome?

            RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
                isPresented: binding,
                controller: controller,
                appID: "123",
                code: "PROMO",
                systemOpenURL: { _, completion in completion(true) },
                onCompletion: { receivedOutcome = $0 }
            )

            // Must NOT mutate binding synchronously during view update.
            #expect(isPresented == true)

            for _ in 0..<200 where receivedOutcome == nil {
                await Task.yield()
            }
            #expect(isPresented == false)
            #expect(controller.isAwaitingExternalRedemption == false)
            #expect(controller.isRedeemingCode == false)
            if case .failed(let error) = receivedOutcome {
                #expect((error as? RedeemCodeError) == .unableToOpenRedemptionURL(expectedURL))
            } else {
                Issue.record("Expected .failed(unableToOpenRedemptionURL), got \(String(describing: receivedOutcome))")
            }
        }

        // 2. System URL opener succeeding arms pending state and delivers .openedExternalURL.
        do {
            var isPresented = true
            let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
            let controller = PaywallController(service: MockPaywallService())
            var openedURL: URL?
            var receivedOutcome: RedeemCodeOutcome?

            RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
                isPresented: binding,
                controller: controller,
                appID: "123",
                code: "PROMO",
                systemOpenURL: { url, completion in
                    openedURL = url
                    completion(true)
                },
                onCompletion: { receivedOutcome = $0 }
            )

            #expect(isPresented == true)

            for _ in 0..<200 where receivedOutcome == nil {
                await Task.yield()
            }
            #expect(isPresented == false)
            #expect(openedURL == expectedURL)
            #expect(controller.isAwaitingExternalRedemption == true)
            #expect(controller.isRedeemingCode == false)
            if case .openedExternalURL(let url) = receivedOutcome {
                #expect(url == expectedURL)
            } else {
                Issue.record("Expected .openedExternalURL, got \(String(describing: receivedOutcome))")
            }
        }

        // 2b. System URL opener succeeding after reset() does not re-arm external redemption.
        do {
            var isPresented = true
            let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
            let controller = PaywallController(service: MockPaywallService())
            var capturedCompletion: (@MainActor (Bool) -> Void)?
            var receivedOutcome: RedeemCodeOutcome?

            RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
                isPresented: binding,
                controller: controller,
                appID: "123",
                code: "PROMO",
                systemOpenURL: { _, completion in
                    capturedCompletion = completion
                },
                onCompletion: { receivedOutcome = $0 }
            )

            for _ in 0..<200 where capturedCompletion == nil {
                await Task.yield()
            }
            #expect(controller.isRedeemingCode == true)

            controller.reset()
            capturedCompletion?(true)

            #expect(controller.isAwaitingExternalRedemption == false)
            #expect(controller.isRedeemingCode == false)
            if case .cancelled = receivedOutcome {
                // Expected.
            } else {
                Issue.record("Expected .cancelled after reset, got \(String(describing: receivedOutcome))")
            }
        }

        // 3. Unsupported platform resets binding asynchronously and reports .unsupportedPlatform.
        do {
            var isPresented = true
            let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
            var receivedOutcome: RedeemCodeOutcome?

            RedeemCodeSheetCoordinator.scheduleUnsupportedPlatformFailure(
                isPresented: binding,
                onCompletion: { receivedOutcome = $0 }
            )

            #expect(isPresented == true)

            for _ in 0..<200 where receivedOutcome == nil {
                await Task.yield()
            }
            #expect(isPresented == false)
            if case .failed(let error) = receivedOutcome {
                #expect((error as? RedeemCodeError) == .unsupportedPlatform)
            } else {
                Issue.record("Expected .failed(unsupportedPlatform), got \(String(describing: receivedOutcome))")
            }
        }
    }

    #if os(macOS) && canImport(AppKit)
    @Test(
        "macOS imperative presentOfferCodeRedeemSheet(from: NSViewController) tracks state and classifies cancellation"
    )
    func macOSImperativeViewControllerPresentation() async {
        let refreshCalls = Mutex(0)
        let service = CountingViewPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return EntitlementSnapshot(isPro: true)
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let viewController = NSViewController()

        var sawRedeeming = false
        let successOutcome = await controller.presentOfferCodeRedeemSheet(
            from: viewController,
            presenter: { _ in
                sawRedeeming = controller.isRedeemingCode
            }
        )
        #expect(sawRedeeming == true)
        #expect(controller.isRedeemingCode == false)
        #expect(refreshCalls.withLock { $0 } == 1)
        if case .redeemed(let productID) = successOutcome {
            #expect(productID == nil)
        } else {
            Issue.record("Expected .redeemed(productID: nil), got \(successOutcome)")
        }

        let cancelledOutcome = await controller.presentOfferCodeRedeemSheet(
            from: viewController,
            presenter: { _ in
                throw StoreKitError.systemError(
                    NSError(domain: SKErrorDomain, code: SKError.paymentCancelled.rawValue)
                )
            }
        )
        #expect(refreshCalls.withLock { $0 } == 1)
        #expect(controller.isRedeemingCode == false)
        if case .cancelled = cancelledOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(cancelledOutcome)")
        }

        let failedOutcome = await controller.presentOfferCodeRedeemSheet(
            from: viewController,
            presenter: { _ in
                throw StoreKitError.networkError(URLError(.timedOut))
            }
        )
        #expect(refreshCalls.withLock { $0 } == 2)
        if case .failed(let error) = failedOutcome {
            #expect(error is StoreKitError)
        } else {
            Issue.record("Expected .failed, got \(failedOutcome)")
        }
    }

    @Test("macOS imperative presentOfferCodeRedeemSheet cancels without presenting while restore is active")
    func macOSImperativePresentationBlockedWhileRestoring() async throws {
        let restoreGate = ViewTestGate()
        let service = GatedRestoreViewPaywallService(gate: restoreGate)
        let controller = PaywallController(service: service, openURL: { _ in })
        let viewController = NSViewController()

        let restoreTask = try #require(controller.startRestore())
        #expect(controller.isRestoring == true)

        var presented = false
        let outcome = await controller.presentOfferCodeRedeemSheet(
            from: viewController,
            presenter: { _ in
                presented = true
            }
        )
        #expect(presented == false)
        guard case .cancelled = outcome else {
            Issue.record("Expected .cancelled while restoring, got \(outcome)")
            return
        }

        await restoreGate.release()
        await restoreTask.value
        #expect(controller.isRestoring == false)
    }

    #if compiler(>=6.4)
    @available(macOS 27.0, *)
    @Test(
        "macOS 27 imperative presentOfferCodeRedeemSheet(from: NSWindow, options:) verifies productID before finishing"
    )
    func macOS27ImperativeWindowPresentation() async {
        let refreshCalls = Mutex(0)
        let service = CountingViewPaywallService {
            refreshCalls.withLock { $0 += 1 }
            return EntitlementSnapshot(isPro: true)
        }
        let controller = PaywallController(service: service, openURL: { _ in })
        let window = NSWindow()

        let finishedConfigured = Mutex(false)
        let configuredOutcome = await controller.presentOfferCodeRedeemSheet(
            from: window,
            options: [],
            productIDs: ["com.example.pro"],
            presenter: { _, _ in
                .verified(
                    productID: "com.example.pro",
                    finish: { finishedConfigured.withLock { $0 = true } }
                )
            }
        )
        #expect(finishedConfigured.withLock { $0 } == true)
        #expect(refreshCalls.withLock { $0 } == 1)
        if case .redeemed(let productID) = configuredOutcome {
            #expect(productID == "com.example.pro")
        } else {
            Issue.record("Expected .redeemed(com.example.pro), got \(configuredOutcome)")
        }

        let finishedUnrelated = Mutex(false)
        let unrelatedOutcome = await controller.presentOfferCodeRedeemSheet(
            from: window,
            options: [],
            productIDs: ["com.example.pro"],
            presenter: { _, _ in
                .verified(
                    productID: "com.example.other",
                    finish: { finishedUnrelated.withLock { $0 = true } }
                )
            }
        )
        #expect(finishedUnrelated.withLock { $0 } == false)
        #expect(refreshCalls.withLock { $0 } == 2)
        if case .redeemed(let productID) = unrelatedOutcome {
            #expect(productID == "com.example.other")
        } else {
            Issue.record("Expected .redeemed(com.example.other), got \(unrelatedOutcome)")
        }

        let cancelOutcome = await controller.presentOfferCodeRedeemSheet(
            from: window,
            options: [],
            productIDs: ["com.example.pro"],
            presenter: { _, _ in
                throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
            }
        )
        #expect(refreshCalls.withLock { $0 } == 2)
        if case .cancelled = cancelOutcome {
            // Expected.
        } else {
            Issue.record("Expected .cancelled, got \(cancelOutcome)")
        }

        struct UnverifiedSignatureError: Error {}
        let unverifiedOutcome = await controller.presentOfferCodeRedeemSheet(
            from: window,
            options: [],
            productIDs: ["com.example.pro"],
            presenter: { _, _ in
                .unverified(UnverifiedSignatureError())
            }
        )
        #expect(refreshCalls.withLock { $0 } == 3)
        if case .failed(let error) = unverifiedOutcome {
            #expect(error is UnverifiedSignatureError)
        } else {
            Issue.record("Expected .failed(UnverifiedSignatureError), got \(unverifiedOutcome)")
        }
    }
    #endif
    #endif

    @Test("external URL handoff with custom URL opener reports .cancelled when reset occurs mid-openURL")
    func externalURLHandoffReportsCancelledOnReset() async {
        let gate = ViewTestGate()
        let controller = PaywallController(
            service: MockPaywallService(),
            openURL: { _ in
                await gate.wait()
                return true
            }
        )
        var isPresented = true
        let binding = Binding(get: { isPresented }, set: { isPresented = $0 })
        var receivedOutcome: RedeemCodeOutcome?

        RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
            isPresented: binding,
            controller: controller,
            appID: "123",
            code: "PROMO",
            systemOpenURL: { _, completion in
                Issue.record("System URL opener must not be called when custom opener is configured")
                completion(true)
            },
            onCompletion: { receivedOutcome = $0 }
        )

        await gate.waitUntilParked()
        controller.reset()
        await gate.release()

        for _ in 0..<200 where receivedOutcome == nil {
            await Task.yield()
        }
        #expect(isPresented == false)
        #expect(controller.isAwaitingExternalRedemption == false)
        guard case .cancelled = receivedOutcome else {
            Issue.record("Expected .cancelled after reset mid-openURL, got \(String(describing: receivedOutcome))")
            return
        }
    }
}

private actor ViewTestGate {
    private var parked: CheckedContinuation<Void, Never>?
    private var parkedSignal: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                parked = continuation
                parkedSignal?.resume()
                parkedSignal = nil
            }
        }
    }

    func waitUntilParked() async {
        if parked != nil || released { return }
        await withCheckedContinuation { continuation in
            if parked != nil || released {
                continuation.resume()
            } else {
                parkedSignal = continuation
            }
        }
    }

    func release() {
        released = true
        parked?.resume()
        parked = nil
        parkedSignal?.resume()
        parkedSignal = nil
    }
}

private struct GatedPaywallService: PaywallService {
    let gate: ViewTestGate
    func customerInfo() async throws -> EntitlementSnapshot {
        await gate.wait()
        return .free
    }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot { .free }
}

private struct CountingViewPaywallService: PaywallService {
    let onCustomerInfo: @Sendable () async throws -> EntitlementSnapshot
    func customerInfo() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot { try await onCustomerInfo() }
}

private struct GatedRestoreViewPaywallService: PaywallService {
    let gate: ViewTestGate
    func customerInfo() async throws -> EntitlementSnapshot { .free }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
    func restorePurchases() async throws -> EntitlementSnapshot {
        await gate.wait()
        return EntitlementSnapshot(isPro: true)
    }
}
#endif
