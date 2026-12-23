//
//  PaywallSheetModifier.swift
//  PaywallCore
//

#if canImport(SwiftUI)
public import SwiftUI

/// Internal `Identifiable` wrapper for `PaywallController.requestedReason` so
/// `SwiftUI.sheet(item:)` preserves the dismissed reason string throughout the
/// sheet's dismiss animation without a retroactive `String: Identifiable`
/// conformance.
struct PaywallSheetReasonItem: Identifiable, Equatable, Hashable, Sendable {
    let reason: String

    var id: String { reason }
}

@MainActor
enum PaywallSheetBindings {
    static func isPresentedBinding(for controller: PaywallController) -> Binding<Bool> {
        Binding(
            get: { controller.isPresented },
            set: { presented in
                if !presented, controller.isPresented {
                    controller.dismiss()
                }
            }
        )
    }

    static func reasonItemBinding(for controller: PaywallController) -> Binding<PaywallSheetReasonItem?> {
        Binding(
            get: { controller.requestedReason.map(PaywallSheetReasonItem.init(reason:)) },
            set: { item in
                if let item {
                    if controller.requestedReason != item.reason {
                        controller.request(reason: item.reason)
                    }
                } else if controller.isPresented {
                    controller.dismiss()
                }
            }
        )
    }
}

extension View {
    /// Presents a custom paywall sheet when `controller.isPresented` becomes
    /// `true`, calling ``PaywallController/dismiss()`` when the sheet closes.
    ///
    /// - Parameters:
    ///   - controller: The observable paywall controller.
    ///   - content: Builder creating the custom paywall view.
    /// - Returns: A view that presents `content` as a modal sheet while
    ///   `controller.isPresented` is `true`.
    public func paywallSheet<Content: View>(
        controller: PaywallController,
        @ViewBuilder content: @escaping @MainActor () -> Content
    ) -> some View {
        sheet(
            isPresented: PaywallSheetBindings.isPresentedBinding(for: controller),
            content: content
        )
    }

    /// Presents a custom paywall sheet backed by `SwiftUI.sheet(item:)` when
    /// `controller.requestedReason` is non-`nil`, delivering the presented
    /// reason string to `content` and calling ``PaywallController/dismiss()``
    /// when the sheet closes.
    ///
    /// Because the reason string is captured as the sheet item, it remains
    /// available to `content` for the full dismiss animation after
    /// ``PaywallController/dismiss()`` clears `controller.requestedReason`.
    ///
    /// - Parameters:
    ///   - controller: The observable paywall controller.
    ///   - content: Builder receiving the non-optional requested reason string.
    /// - Returns: A view that presents `content` as an item-backed modal sheet
    ///   while `controller.requestedReason` is non-`nil`.
    public func paywallSheet<Content: View>(
        controller: PaywallController,
        @ViewBuilder content: @escaping @MainActor (String) -> Content
    ) -> some View {
        sheet(item: PaywallSheetBindings.reasonItemBinding(for: controller)) { item in
            content(item.reason)
        }
    }
}
#endif
