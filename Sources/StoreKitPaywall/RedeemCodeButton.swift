//
//  RedeemCodeButton.swift
//  StoreKitPaywall
//
//  Reusable SwiftUI button for presenting cross-platform offer-code redemption.
//

#if canImport(StoreKit) && canImport(SwiftUI)
public import Foundation
public import PaywallCore
public import SwiftUI

/// Reusable button that presents offer-code redemption across iOS, iPadOS,
/// Mac Catalyst, macOS, and visionOS, automatically disabling while `controller`
/// is busy (`isLoading` or `isRedeemingCode`) and refreshing entitlements upon
/// completion.
///
/// Renders as an `EmptyView` on platforms where offer-code redemption is
/// unavailable (such as tvOS and watchOS).
///
/// When `isPresented` is omitted, the button manages presentation state
/// internally. Supplying an external `isPresented` binding lets surrounding
/// views observe or programmatically trigger the button's attached
/// `.redeemCodeSheet(...)` modifier without attaching a second modifier.
public struct RedeemCodeButton<Label: View>: View {
    /// `true` on platforms where offer-code redemption is supported.
    public static var isSupported: Bool { PaywallController.isRedeemCodeSupported }

    @MainActor
    static func isDisabled(for controller: PaywallController) -> Bool {
        controller.isLoading || controller.isRedeemingCode
    }

    private let controller: PaywallController
    private let externalIsPresented: Binding<Bool>?
    private let appID: String?
    private let code: String?
    private let productIDs: Set<String>?
    private let onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)?
    private let shouldFinishTransaction: (@MainActor (String) -> Bool)?
    private let label: Label

    @SwiftUI.State private var internalIsPresented = false

    /// Creates a redeem-code button with a custom label.
    ///
    /// - Parameters:
    ///   - controller: Paywall controller refreshed after redemption finishes.
    ///   - isPresented: Optional external binding driving the attached
    ///     `.redeemCodeSheet(...)` presentation.
    ///   - appID: Optional numeric App Store Connect Apple ID used when routing
    ///     a pre-filled `code` through ``PaywallCore/RedeemCodeURL``.
    ///   - code: Optional offer code to pre-fill via external App Store URL
    ///     handoff. Omit or pass `nil` for the native in-app sheet.
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     OS 27+ transactions may be finished automatically.
    ///   - onCompletion: Optional callback invoked with a ``RedeemCodeOutcome``.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup for OS 27+ transaction finishing.
    ///   - label: View builder describing the button label.
    public init(
        controller: PaywallController,
        isPresented: Binding<Bool>? = nil,
        appID: String? = nil,
        code: String? = nil,
        productIDs: Set<String>? = nil,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil,
        @ViewBuilder label: () -> Label
    ) {
        self.controller = controller
        self.externalIsPresented = isPresented
        self.appID = appID
        self.code = code
        self.productIDs = productIDs
        self.onCompletion = onCompletion
        self.shouldFinishTransaction = shouldFinishTransaction
        self.label = label()
    }

    /// Button body presenting the redemption modifier, or `EmptyView` on
    /// unsupported platforms (forwarding any external `isPresented` binding to
    /// `.redeemCodeSheet` so programmatic triggers still reset and report
    /// ``PaywallCore/RedeemCodeError/unsupportedPlatform``).
    public var body: some View {
        if Self.isSupported {
            let presentationBinding = externalIsPresented ?? $internalIsPresented
            Button {
                presentationBinding.wrappedValue = true
            } label: {
                label
            }
            .disabled(Self.isDisabled(for: controller))
            .redeemCodeSheet(
                isPresented: presentationBinding,
                controller: controller,
                appID: appID,
                code: code,
                productIDs: productIDs,
                onCompletion: onCompletion,
                shouldFinishTransaction: shouldFinishTransaction
            )
        } else if let externalIsPresented {
            EmptyView()
                .redeemCodeSheet(
                    isPresented: externalIsPresented,
                    controller: controller,
                    appID: appID,
                    code: code,
                    productIDs: productIDs,
                    onCompletion: onCompletion,
                    shouldFinishTransaction: shouldFinishTransaction
                )
        }
    }
}

extension RedeemCodeButton where Label == Text {
    /// Creates a redeem-code button with a localized string key title.
    ///
    /// - Parameters:
    ///   - titleKey: Localized button title (defaults to `"Redeem Code"`).
    ///   - controller: Paywall controller refreshed after redemption finishes.
    ///   - isPresented: Optional external binding driving the attached
    ///     `.redeemCodeSheet(...)` presentation.
    ///   - appID: Optional numeric App Store Connect Apple ID used when routing
    ///     a pre-filled `code` through ``PaywallCore/RedeemCodeURL``.
    ///   - code: Optional offer code to pre-fill via external App Store URL
    ///     handoff. Omit or pass `nil` for the native in-app sheet.
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     OS 27+ transactions may be finished automatically.
    ///   - onCompletion: Optional callback invoked with a ``RedeemCodeOutcome``.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup for OS 27+ transaction finishing.
    public init(
        _ titleKey: LocalizedStringKey = "Redeem Code",
        controller: PaywallController,
        isPresented: Binding<Bool>? = nil,
        appID: String? = nil,
        code: String? = nil,
        productIDs: Set<String>? = nil,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil
    ) {
        self.init(
            controller: controller,
            isPresented: isPresented,
            appID: appID,
            code: code,
            productIDs: productIDs,
            onCompletion: onCompletion,
            shouldFinishTransaction: shouldFinishTransaction
        ) {
            Text(titleKey)
        }
    }

    /// Creates a redeem-code button with a `LocalizedStringResource` title.
    ///
    /// - Parameters:
    ///   - titleResource: Localized string resource describing the button title.
    ///   - controller: Paywall controller refreshed after redemption finishes.
    ///   - isPresented: Optional external binding driving the attached
    ///     `.redeemCodeSheet(...)` presentation.
    ///   - appID: Optional numeric App Store Connect Apple ID used when routing
    ///     a pre-filled `code` through ``PaywallCore/RedeemCodeURL``.
    ///   - code: Optional offer code to pre-fill via external App Store URL
    ///     handoff. Omit or pass `nil` for the native in-app sheet.
    ///   - productIDs: Optional allowlist of product identifiers whose verified
    ///     OS 27+ transactions may be finished automatically.
    ///   - onCompletion: Optional callback invoked with a ``RedeemCodeOutcome``.
    ///   - shouldFinishTransaction: Optional predicate overriding `productIDs`
    ///     and configured service lookup for OS 27+ transaction finishing.
    @_disfavoredOverload
    public init(
        _ titleResource: LocalizedStringResource,
        controller: PaywallController,
        isPresented: Binding<Bool>? = nil,
        appID: String? = nil,
        code: String? = nil,
        productIDs: Set<String>? = nil,
        onCompletion: (@MainActor (RedeemCodeOutcome) -> Void)? = nil,
        shouldFinishTransaction: (@MainActor (String) -> Bool)? = nil
    ) {
        self.init(
            controller: controller,
            isPresented: isPresented,
            appID: appID,
            code: code,
            productIDs: productIDs,
            onCompletion: onCompletion,
            shouldFinishTransaction: shouldFinishTransaction
        ) {
            Text(titleResource)
        }
    }
}

#Preview("Settings Row") {
    let controller = PaywallController(service: MockPaywallService())
    Form {
        RedeemCodeButton(controller: controller, appID: "1234567890")
    }
}

#Preview("Paywall Action") {
    let controller = PaywallController(service: MockPaywallService())
    VStack(spacing: 12) {
        RedeemCodeButton(controller: controller, appID: "1234567890") {
            SwiftUI.Label("Redeem Offer Code", systemImage: "giftcard")
        }
        .buttonStyle(.bordered)
    }
    .padding()
}
#endif
