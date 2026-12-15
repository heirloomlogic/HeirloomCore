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

extension View {
    /// Presents a cross-platform offer-code redemption flow while `isPresented`
    /// is `true` and automatically refreshes entitlements on `controller`.
    ///
    /// On iOS, iPadOS, Mac Catalyst, and visionOS, this presents StoreKit's
    /// native in-app `.offerCodeRedemption` sheet. On macOS, it opens
    /// `https://apps.apple.com/redeem` (with optional `appID` and `code` query
    /// parameters) and refreshes `controller` when the app returns to the
    /// foreground. On tvOS and watchOS, setting `isPresented` to `true` resets
    /// the binding and invokes `onCompletion` with
    /// ``PaywallCore/RedeemCodeError/unsupportedPlatform``.
    ///
    /// - Parameters:
    ///   - isPresented: Binding controlling presentation of the redemption flow.
    ///   - controller: Paywall controller refreshed after redemption completes.
    ///   - appID: Optional numeric App Store Connect Apple ID for macOS URL routing.
    ///   - code: Optional offer code to pre-fill in the macOS redemption URL.
    ///   - onCompletion: Optional callback invoked after entitlement refresh
    ///     (on iOS/visionOS) or after URL handoff (on macOS).
    /// - Returns: A view configured with offer-code redemption support.
    public func redeemCodeSheet(
        isPresented: Binding<Bool>,
        controller: PaywallController,
        appID: String? = nil,
        code: String? = nil,
        onCompletion: (@MainActor (Result<Void, any Error>) -> Void)? = nil
    ) -> some View {
        modifier(
            RedeemCodeSheetModifier(
                isPresented: isPresented,
                controller: controller,
                appID: appID,
                code: code,
                onCompletion: onCompletion
            )
        )
    }
}

private struct RedeemCodeSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let controller: PaywallController
    let appID: String?
    let code: String?
    let onCompletion: (@MainActor (Result<Void, any Error>) -> Void)?

    #if os(macOS)
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    #endif

    func body(content: Content) -> some View {
        #if os(iOS) || os(visionOS)
        #if compiler(>=6.4)
        if #available(iOS 27.0, macCatalyst 27.0, visionOS 27.0, *) {
            content.offerCodeRedemption(options: [], isPresented: $isPresented) { result in
                switch result {
                case .success(.verified(let transaction)):
                    controller.scheduleRedemptionRefresh(
                        beforeRefresh: { await transaction.finish() },
                        onFinished: { onCompletion?(.success(())) }
                    )
                case .success(.unverified(_, let error)):
                    controller.scheduleRedemptionRefresh(onFinished: {
                        onCompletion?(.failure(error))
                    })
                case .failure(let error):
                    controller.scheduleRedemptionRefresh(onFinished: {
                        onCompletion?(.failure(error))
                    })
                }
            }
        } else {
            legacyOfferCodeRedemption(for: content)
        }
        #else
        legacyOfferCodeRedemption(for: content)
        #endif
        #elseif os(macOS)
        content
            .onChange(of: isPresented, initial: true) { _, newValue in
                guard newValue else { return }
                isPresented = false
                if controller.hasCustomURLOpener {
                    Task { @MainActor in
                        await controller.openRedeemCode(appID: appID, code: code)
                        onCompletion?(.success(()))
                    }
                } else {
                    let url = RedeemCodeURL.url(appID: appID, code: code)
                    openURL(url) { accepted in
                        if accepted {
                            controller.beginExternalRedemption()
                            onCompletion?(.success(()))
                        } else {
                            onCompletion?(.failure(RedeemCodeError.unableToOpenRedemptionURL(url)))
                        }
                    }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active, controller.isAwaitingExternalRedemption else { return }
                Task { @MainActor in
                    await controller.refreshIfAwaitingExternalRedemption()
                }
            }
        #else
        content
            .onChange(of: isPresented, initial: true) { _, newValue in
                guard newValue else { return }
                isPresented = false
                onCompletion?(.failure(RedeemCodeError.unsupportedPlatform))
            }
        #endif
    }

    #if os(iOS) || os(visionOS)
    @ViewBuilder
    private func legacyOfferCodeRedemption(for content: Content) -> some View {
        content.offerCodeRedemption(isPresented: $isPresented) { result in
            controller.scheduleRedemptionRefresh(onFinished: {
                onCompletion?(result)
            })
        }
    }
    #endif
}
#endif
