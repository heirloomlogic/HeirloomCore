//
//  RedeemCodeViewTests.swift
//  StoreKitPaywallTests
//
//  Verifies SwiftUI RedeemCodeButton and .redeemCodeSheet construction and
//  platform support reporting.
//

#if canImport(StoreKit) && canImport(SwiftUI)
import PaywallCore
import SwiftUI
import Testing

@testable import StoreKitPaywall

@Suite("RedeemCodeViews")
@MainActor
struct RedeemCodeViewTests {
    @Test("RedeemCodeButton and redeemCodeSheet modifier construct cleanly")
    func viewsConstruct() {
        let controller = PaywallController(service: MockPaywallService(), openURL: { _ in })

        #if os(iOS) || os(macOS) || os(visionOS)
        #expect(RedeemCodeButton<Text>.isSupported == true)
        #expect(PaywallController.isRedeemCodeSupported == true)
        #else
        #expect(RedeemCodeButton<Text>.isSupported == false)
        #expect(PaywallController.isRedeemCodeSupported == false)
        #endif

        _ = RedeemCodeButton(controller: controller)
        _ = RedeemCodeButton("Redeem Offer", controller: controller, appID: "123", code: "PROMO")
        _ = RedeemCodeButton(controller: controller) {
            Label("Redeem", systemImage: "giftcard")
        }
        _ = Text("Settings").redeemCodeSheet(
            isPresented: .constant(false),
            controller: controller,
            appID: "123",
            code: "PROMO",
            onCompletion: { _ in }
        )
    }
}
#endif
