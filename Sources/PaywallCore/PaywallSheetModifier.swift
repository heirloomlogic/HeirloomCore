//
//  PaywallSheetModifier.swift
//  PaywallCore
//

#if canImport(SwiftUI)
public import SwiftUI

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
            isPresented: Binding(
                get: { controller.isPresented },
                set: { presented in
                    if !presented, controller.isPresented {
                        controller.dismiss()
                    }
                }
            ),
            content: content
        )
    }
}
#endif
