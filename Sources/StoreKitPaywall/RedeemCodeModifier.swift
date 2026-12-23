//
//  RedeemCodeModifier.swift
//  StoreKitPaywall
//
//  Cross-platform SwiftUI offer-code redemption sheet modifier.
//

#if canImport(StoreKit) && canImport(SwiftUI)
import Foundation
public import PaywallCore
import StoreKit
public import SwiftUI
import Synchronization

extension View {
    /// Presents a cross-platform offer-code redemption flow while `isPresented`
    /// is `true`, updates ``PaywallCore/PaywallController/isRedeemingCode``, and
    /// automatically refreshes entitlements on `controller`.
    ///
    /// On iOS, iPadOS, Mac Catalyst, macOS 15+, and visionOS, this presents
    /// StoreKit's native in-app `.offerCodeRedemption` sheet whenever `code` is
    /// `nil` or blank. Passing a non-empty pre-filled `code` routes through
    /// ``PaywallCore/RedeemCodeURL`` and `openURL`, arming automatic foreground
    /// entitlement refresh on success. On tvOS and watchOS, presenting resets
    /// `isPresented` asynchronously and invokes `onCompletion` with
    /// `.failed(RedeemCodeError.unsupportedPlatform)`.
    ///
    /// Completion timing:
    /// - **Native sheet**: `.redeemed(productID:)` and `.failed(_:)` fire after
    ///   the entitlement refresh completes (or even if the refresh task is
    ///   superseded or cancelled). `.cancelled` fires immediately without
    ///   refreshing entitlements.
    /// - **External URL handoff**: `.openedExternalURL(_:)` and `.failed(_:)`
    ///   fire as soon as the URL opener reports whether handoff succeeded;
    ///   entitlement refresh runs when the app returns to the foreground.
    ///
    /// On OS 27+, verified transactions are checked against
    /// `shouldFinishTransaction`, then `productIDs`, then the environment's
    /// ``StoreKitPaywallService``, then `controller`'s underlying
    /// ``StoreKitPaywallService`` before calling `transaction.finish()`.
    /// Unrelated verified transactions still trigger an entitlement refresh
    /// without calling `finish()`.
    ///
    /// - Parameters:
    ///   - isPresented: Binding controlling presentation of the redemption flow.
    ///   - controller: Paywall controller refreshed after redemption completes.
    ///   - appID: Optional numeric App Store Connect Apple ID used when routing
    ///     a pre-filled `code` through ``PaywallCore/RedeemCodeURL``.
    ///   - code: Optional offer code to pre-fill via external App Store URL
    ///     handoff. Omit or pass `nil` to present the native in-app sheet.
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     OS 27+ transactions may be finished automatically.
    ///   - onCompletion: Optional callback invoked with a ``RedeemCodeOutcome``.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup for OS 27+ transaction finishing.
    /// - Returns: A view configured with offer-code redemption support.
    public func redeemCodeSheet(
        isPresented: Binding<Bool>,
        controller: PaywallController,
        appID: String? = nil,
        code: String? = nil,
        productIDs: Set<String>? = nil,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil
    ) -> some View {
        modifier(
            RedeemCodeSheetModifier(
                isPresented: isPresented,
                controller: controller,
                appID: appID,
                code: code,
                productIDs: productIDs,
                onCompletion: onCompletion,
                shouldFinishTransaction: shouldFinishTransaction
            )
        )
    }
}

enum RedeemCodeSheetRouting: Equatable {
    case nativeSheet
    case externalURLHandoff(code: String)
    case unsupportedPlatform

    static func mode(for code: String?) -> RedeemCodeSheetRouting {
        #if os(iOS) || os(macOS) || os(visionOS)
        if let normalizedCode = RedeemCodeURL.normalizedComponent(code) {
            return .externalURLHandoff(code: normalizedCode)
        }
        return .nativeSheet
        #else
        _ = code
        return .unsupportedPlatform
        #endif
    }
}

final class RedemptionPresentationState: Sendable {
    private struct Storage: Sendable {
        var activeToken: RedemptionToken?
        weak var owner: PaywallController?
    }

    private let storage = Mutex(Storage())

    @MainActor
    func begin(on controller: PaywallController) {
        let existingOwner = storage.withLock { $0.owner }
        if existingOwner !== controller {
            end()
        }
        let hasActiveToken = storage.withLock { $0.activeToken != nil }
        guard !hasActiveToken else { return }
        let token = controller.beginRedeemingCode()
        storage.withLock { state in
            state.owner = controller
            state.activeToken = token
        }
    }

    @MainActor
    func end() {
        let (token, previousOwner) = takeActiveToken()
        if let token, let previousOwner {
            previousOwner.endRedeemingCode(token)
        }
    }

    deinit {
        let (token, previousOwner) = takeActiveToken()
        if let token, let previousOwner {
            Task { @MainActor in
                previousOwner.endRedeemingCode(token)
            }
        }
    }

    private func takeActiveToken() -> (RedemptionToken?, PaywallController?) {
        storage.withLock { state in
            let snapshot = (state.activeToken, state.owner)
            state.activeToken = nil
            state.owner = nil
            return snapshot
        }
    }
}

@MainActor
enum RedeemCodeSheetCoordinator {
    static func nativeSheetBinding(
        isPresented: Binding<Bool>,
        code: String?,
        isBlocked: Bool = false
    ) -> Binding<Bool> {
        let hasPrefilledCode = RedeemCodeURL.normalizedComponent(code) != nil
        return Binding(
            get: { isPresented.wrappedValue && !hasPrefilledCode && !isBlocked },
            set: { newValue in
                guard !hasPrefilledCode else { return }
                guard !isBlocked || !newValue else { return }
                isPresented.wrappedValue = newValue
            }
        )
    }

    static func isPresentationBlocked(for controller: PaywallController) -> Bool {
        controller.isPurchasing || controller.isRestoring
    }

    static func handleBlockingStateChange(
        isBlocked: Bool,
        isPresented: Binding<Bool>,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        guard isBlocked, isPresented.wrappedValue else { return }
        scheduleBlockedPresentationCancellation(
            isPresented: isPresented,
            onCompletion: onCompletion
        )
    }

    static func scheduleBlockedPresentationCancellation(
        isPresented: Binding<Bool>,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        Task { @MainActor in
            guard isPresented.wrappedValue else { return }
            isPresented.wrappedValue = false
            onCompletion?(.cancelled)
        }
    }

    static func handleLegacyCompletion(
        _ result: Result<Void, any Error>,
        controller: PaywallController,
        presentationState: RedemptionPresentationState?,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        switch result {
        case .success:
            completeWithRefresh(
                outcome: .redeemed(productID: nil),
                controller: controller,
                presentationState: presentationState,
                onCompletion: onCompletion
            )
        case .failure(let error):
            handleFailure(
                error: error,
                controller: controller,
                presentationState: presentationState,
                onCompletion: onCompletion
            )
        }
    }

    static func handleVerifiedTransaction(
        productID: String,
        finish: @escaping @Sendable () async -> Void,
        policy: RedemptionTransactionPolicy,
        controller: PaywallController,
        presentationState: RedemptionPresentationState?,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        completeWithRefresh(
            beforeRefresh: policy.shouldFinish(productID: productID) ? finish : nil,
            outcome: .redeemed(productID: productID),
            controller: controller,
            presentationState: presentationState,
            onCompletion: onCompletion
        )
    }

    static func handleUnverifiedTransaction(
        error: any Error,
        controller: PaywallController,
        presentationState: RedemptionPresentationState?,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        completeWithRefresh(
            outcome: .failed(error),
            controller: controller,
            presentationState: presentationState,
            onCompletion: onCompletion
        )
    }

    static func handleFailure(
        error: any Error,
        controller: PaywallController,
        presentationState: RedemptionPresentationState?,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        if RedeemCodeCancellation.isCancellation(error) {
            presentationState?.end()
            onCompletion?(.cancelled)
            return
        }
        completeWithRefresh(
            outcome: .failed(error),
            controller: controller,
            presentationState: presentationState,
            onCompletion: onCompletion
        )
    }

    private static func completeWithRefresh(
        beforeRefresh: (@Sendable () async -> Void)? = nil,
        outcome: RedeemCodeOutcome,
        controller: PaywallController,
        presentationState: RedemptionPresentationState?,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        if let beforeRefresh {
            controller.scheduleRedemptionRefresh(
                beforeRefresh: beforeRefresh,
                onFinished: {
                    onCompletion?(outcome)
                }
            )
        } else {
            controller.scheduleRedemptionRefresh(
                onFinished: {
                    onCompletion?(outcome)
                }
            )
        }
        presentationState?.end()
    }

    static func scheduleExternalURLHandoff(
        isPresented: Binding<Bool>,
        controller: PaywallController,
        appID: String?,
        code: String?,
        systemOpenURL: @escaping @MainActor (URL, @escaping @MainActor (Bool) -> Void) -> Void,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        Task { @MainActor in
            guard isPresented.wrappedValue else { return }
            isPresented.wrappedValue = false
            guard !isPresentationBlocked(for: controller) else {
                onCompletion?(.cancelled)
                return
            }
            let url = RedeemCodeURL.url(appID: appID, code: code)
            if controller.hasCustomURLOpener {
                switch await controller.openRedeemCodeOutcome(appID: appID, code: code) {
                case .opened:
                    onCompletion?(.openedExternalURL(url))
                case .failedToOpen:
                    onCompletion?(.failed(RedeemCodeError.unableToOpenRedemptionURL(url)))
                case .cancelled:
                    onCompletion?(.cancelled)
                }
            } else {
                let token = controller.beginRedeemingCode()
                systemOpenURL(url) { accepted in
                    let stillActive = controller.endRedeemingCode(token)
                    if accepted, stillActive {
                        controller.beginExternalRedemption()
                        onCompletion?(.openedExternalURL(url))
                    } else if !accepted {
                        onCompletion?(.failed(RedeemCodeError.unableToOpenRedemptionURL(url)))
                    } else {
                        onCompletion?(.cancelled)
                    }
                }
            }
        }
    }

    static func scheduleUnsupportedPlatformFailure(
        isPresented: Binding<Bool>,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    ) {
        Task { @MainActor in
            guard isPresented.wrappedValue else { return }
            isPresented.wrappedValue = false
            onCompletion?(.failed(RedeemCodeError.unsupportedPlatform))
        }
    }
}

private struct PresentationTaskKey: Equatable {
    let isPresented: Bool
    let controllerID: ObjectIdentifier
}

struct RedeemCodeSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let controller: PaywallController
    let appID: String?
    let code: String?
    let productIDs: Set<String>?
    let onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    let shouldFinishTransaction: (@MainActor (String) -> Bool)?

    #if os(iOS) || os(macOS) || os(visionOS)
    @SwiftUI.State private var presentationState: RedemptionPresentationState?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.storeKitPaywallService) private var storeKitPaywallService
    #endif

    func body(content: Content) -> some View {
        #if os(iOS) || os(macOS) || os(visionOS)
        let hasPrefilledCode = RedeemCodeURL.normalizedComponent(code) != nil
        let isBlocked = RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller)
        let isNativePresented = isPresented && !hasPrefilledCode && !isBlocked
        nativeOfferCodeSheet(
            for: content,
            binding: RedeemCodeSheetCoordinator.nativeSheetBinding(
                isPresented: $isPresented,
                code: code,
                isBlocked: isBlocked
            )
        )
        .task(
            id: PresentationTaskKey(
                isPresented: isNativePresented,
                controllerID: ObjectIdentifier(controller)
            )
        ) {
            guard !Task.isCancelled else { return }
            if isNativePresented, !RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) {
                let state = presentationState ?? RedemptionPresentationState()
                if presentationState == nil {
                    presentationState = state
                }
                state.begin(on: controller)
            } else {
                presentationState?.end()
            }
        }
        .onChange(of: isPresented, initial: true) { _, newValue in
            guard newValue else { return }
            if RedeemCodeSheetCoordinator.isPresentationBlocked(for: controller) {
                RedeemCodeSheetCoordinator.scheduleBlockedPresentationCancellation(
                    isPresented: $isPresented,
                    onCompletion: onCompletion
                )
                return
            }
            guard RedeemCodeURL.normalizedComponent(code) != nil else { return }
            let openURLAction = openURL
            RedeemCodeSheetCoordinator.scheduleExternalURLHandoff(
                isPresented: $isPresented,
                controller: controller,
                appID: appID,
                code: code,
                systemOpenURL: { url, completion in
                    openURLAction(url) { accepted in
                        completion(accepted)
                    }
                },
                onCompletion: onCompletion
            )
        }
        .onChange(of: isBlocked) { _, nowBlocked in
            RedeemCodeSheetCoordinator.handleBlockingStateChange(
                isBlocked: nowBlocked,
                isPresented: $isPresented,
                onCompletion: onCompletion
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, controller.isAwaitingExternalRedemption else { return }
            Task { @MainActor in
                await controller.refreshIfAwaitingExternalRedemption()
            }
        }
        .onDisappear {
            presentationState?.end()
        }
        #else
        unsupportedPlatform(for: content)
        #endif
    }

    #if os(iOS) || os(macOS) || os(visionOS)
    private var transactionPolicy: RedemptionTransactionPolicy {
        RedemptionTransactionPolicy(
            shouldFinishTransaction: shouldFinishTransaction,
            productIDs: productIDs,
            environmentService: storeKitPaywallService,
            controller: controller
        )
    }

    @ViewBuilder
    private func nativeOfferCodeSheet(for content: Content, binding: Binding<Bool>) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, macCatalyst 27.0, visionOS 27.0, *) {
            content.offerCodeRedemption(options: [], isPresented: binding) { result in
                switch result {
                case .success(.verified(let transaction)):
                    RedeemCodeSheetCoordinator.handleVerifiedTransaction(
                        productID: transaction.productID,
                        finish: { await transaction.finish() },
                        policy: transactionPolicy,
                        controller: controller,
                        presentationState: presentationState,
                        onCompletion: onCompletion
                    )
                case .success(.unverified(_, let error)):
                    RedeemCodeSheetCoordinator.handleUnverifiedTransaction(
                        error: error,
                        controller: controller,
                        presentationState: presentationState,
                        onCompletion: onCompletion
                    )
                case .failure(let error):
                    RedeemCodeSheetCoordinator.handleFailure(
                        error: error,
                        controller: controller,
                        presentationState: presentationState,
                        onCompletion: onCompletion
                    )
                }
            }
        } else {
            legacyOfferCodeRedemption(for: content, binding: binding)
        }
        #else
        legacyOfferCodeRedemption(for: content, binding: binding)
        #endif
    }

    @ViewBuilder
    private func legacyOfferCodeRedemption(for content: Content, binding: Binding<Bool>) -> some View {
        content.offerCodeRedemption(isPresented: binding) { result in
            RedeemCodeSheetCoordinator.handleLegacyCompletion(
                result,
                controller: controller,
                presentationState: presentationState,
                onCompletion: onCompletion
            )
        }
    }
    #endif

    @ViewBuilder
    private func unsupportedPlatform(for content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, newValue in
                guard newValue else { return }
                RedeemCodeSheetCoordinator.scheduleUnsupportedPlatformFailure(
                    isPresented: $isPresented,
                    onCompletion: onCompletion
                )
            }
    }
}
#endif
