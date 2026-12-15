//
//  StoreKitPaywallEnvironment.swift
//  StoreKitPaywall
//
//  SwiftUI environment key and view modifier for StoreKitPaywallService.
//

#if canImport(StoreKit) && canImport(SwiftUI)
public import SwiftUI

extension EnvironmentValues {
    /// StoreKit paywall service injected into the SwiftUI environment for custom
    /// paywall UIs loading products or initiating purchases.
    @Entry public var storeKitPaywallService: StoreKitPaywallService? = nil
}

extension View {
    /// Injects `service` into the SwiftUI environment as `\.storeKitPaywallService`.
    ///
    /// - Parameter service: The app's shared ``StoreKitPaywallService``.
    /// - Returns: A view whose subtree can read `@Environment(\.storeKitPaywallService)`.
    public func storeKitPaywallService(_ service: StoreKitPaywallService) -> some View {
        environment(\.storeKitPaywallService, service)
    }
}
#endif
