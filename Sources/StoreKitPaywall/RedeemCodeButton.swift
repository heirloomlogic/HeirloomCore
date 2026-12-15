//
//  RedeemCodeButton.swift
//  StoreKitPaywall
//
//  Reusable SwiftUI button for presenting cross-platform offer-code redemption.
//

#if canImport(StoreKit) && canImport(SwiftUI)
public import PaywallCore
public import SwiftUI

/// Reusable button that presents offer-code redemption across iOS, iPadOS,
/// macOS, and visionOS, automatically refreshing `controller` upon completion.
///
/// Renders as an `EmptyView` on platforms where offer-code redemption is
/// unavailable (such as tvOS and watchOS).
public struct RedeemCodeButton<Label: View>: View {
    /// `true` on platforms where offer-code redemption is supported.
    public static var isSupported: Bool { PaywallController.isRedeemCodeSupported }

    private let controller: PaywallController
    private let appID: String?
    private let code: String?
    private let onCompletion: (@MainActor (Result<Void, any Error>) -> Void)?
    private let label: Label

    @SwiftUI.State private var isPresented = false

    /// Creates a redeem-code button with a custom label.
    ///
    /// - Parameters:
    ///   - controller: Paywall controller refreshed after redemption finishes.
    ///   - appID: Optional numeric App Store Connect Apple ID for macOS URL routing.
    ///   - code: Optional offer code to pre-fill in the macOS redemption URL.
    ///   - onCompletion: Optional callback invoked with the completion result.
    ///   - label: View builder describing the button label.
    public init(
        controller: PaywallController,
        appID: String? = nil,
        code: String? = nil,
        onCompletion: (@MainActor (Result<Void, any Error>) -> Void)? = nil,
        @ViewBuilder label: () -> Label
    ) {
        self.controller = controller
        self.appID = appID
        self.code = code
        self.onCompletion = onCompletion
        self.label = label()
    }

    /// Button body presenting the redemption modifier, or `EmptyView` on
    /// unsupported platforms.
    public var body: some View {
        if Self.isSupported {
            Button {
                isPresented = true
            } label: {
                label
            }
            .redeemCodeSheet(
                isPresented: $isPresented,
                controller: controller,
                appID: appID,
                code: code,
                onCompletion: onCompletion
            )
        }
    }
}

extension RedeemCodeButton where Label == Text {
    /// Creates a redeem-code button with a localized text title.
    ///
    /// - Parameters:
    ///   - titleKey: Localized button title (defaults to `"Redeem Code"`).
    ///   - controller: Paywall controller refreshed after redemption finishes.
    ///   - appID: Optional numeric App Store Connect Apple ID for macOS URL routing.
    ///   - code: Optional offer code to pre-fill in the macOS redemption URL.
    ///   - onCompletion: Optional callback invoked with the completion result.
    public init(
        _ titleKey: LocalizedStringKey = "Redeem Code",
        controller: PaywallController,
        appID: String? = nil,
        code: String? = nil,
        onCompletion: (@MainActor (Result<Void, any Error>) -> Void)? = nil
    ) {
        self.init(
            controller: controller,
            appID: appID,
            code: code,
            onCompletion: onCompletion
        ) {
            Text(titleKey)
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
