//
//  KillswitchBlockerModifier.swift
//  Killswitch
//
//  View modifier that enforces killswitch blocking at the UI layer.
//

#if canImport(SwiftUI)
public import SwiftUI

extension View {
    /// Overlays a non-dismissible blocker when the killswitch verdict is `.blocked`.
    public func killswitchBlocker(
        verdict: KillswitchVerdict,
        onUpdate: (@MainActor () -> Void)?
    ) -> some View {
        modifier(
            KillswitchBlockerModifier(verdict: verdict, onUpdate: onUpdate) {
                title, message, updateHandler in
                KillswitchBlockerView(
                    title: title,
                    message: message,
                    onUpdate: updateHandler
                )
            }
        )
    }

    /// Overlays a custom non-dismissible blocker when the killswitch verdict is `.blocked`.
    public func killswitchBlocker<Blocker: View>(
        verdict: KillswitchVerdict,
        onUpdate: (@MainActor () -> Void)? = nil,
        @ViewBuilder blocker:
            @escaping @MainActor (
                _ title: String?,
                _ message: String?,
                _ onUpdate: (@MainActor () -> Void)?
            ) -> Blocker
    ) -> some View {
        modifier(KillswitchBlockerModifier(verdict: verdict, onUpdate: onUpdate, blocker: blocker))
    }

    /// Overlays a non-dismissible blocker driven by a ``KillswitchController``,
    /// wiring the Update action to ``KillswitchController/openUpdateURL()``.
    public func killswitchBlocker(
        controller: KillswitchController
    ) -> some View {
        modifier(
            ControllerKillswitchBlockerModifier(controller: controller) {
                title, message, onUpdate in
                KillswitchBlockerView(
                    title: title,
                    message: message,
                    onUpdate: onUpdate
                )
            }
        )
    }

    /// Overlays a custom non-dismissible blocker driven by a ``KillswitchController``.
    public func killswitchBlocker<Blocker: View>(
        controller: KillswitchController,
        @ViewBuilder blocker:
            @escaping @MainActor (
                _ title: String?,
                _ message: String?,
                _ onUpdate: (@MainActor () -> Void)?
            ) -> Blocker
    ) -> some View {
        modifier(
            ControllerKillswitchBlockerModifier(controller: controller, blocker: blocker)
        )
    }
}

struct ControllerKillswitchBlockerModifier<Blocker: View>: ViewModifier {
    let controller: KillswitchController
    @ViewBuilder let blocker:
        @MainActor (_ title: String?, _ message: String?, _ onUpdate: (@MainActor () -> Void)?) -> Blocker

    func body(content: Content) -> some View {
        content.modifier(
            KillswitchBlockerModifier(
                verdict: controller.verdict,
                canOpenUpdateURL: controller.canOpenUpdateURL,
                onUpdate: {
                    Task { @MainActor in
                        await controller.openUpdateURL()
                    }
                },
                blocker: blocker
            )
        )
    }
}

struct KillswitchBlockerModifier<Blocker: View>: ViewModifier {
    let verdict: KillswitchVerdict
    var canOpenUpdateURL: Bool? = nil
    var onUpdate: (@MainActor () -> Void)? = nil
    @ViewBuilder let blocker:
        @MainActor (_ title: String?, _ message: String?, _ onUpdate: (@MainActor () -> Void)?) -> Blocker

    private var resolvesOpenableUpdate: Bool {
        if let canOpenUpdateURL {
            return canOpenUpdateURL
        }
        return verdict.openableUpdateURL != nil
    }

    var effectiveOnUpdate: (@MainActor () -> Void)? {
        resolvesOpenableUpdate ? onUpdate : nil
    }

    func body(content: Content) -> some View {
        ZStack {
            content
                .disabled(verdict.isBlocked)
                .accessibilityHidden(verdict.isBlocked)
                .allowsHitTesting(!verdict.isBlocked)

            if case .blocked(let title, let message, _) = verdict {
                blocker(title, message, effectiveOnUpdate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .zIndex(1)
            }
        }
    }
}

struct KillswitchBlockerView: View {
    let title: String?
    let message: String?
    let onUpdate: (@MainActor () -> Void)?

    #if os(watchOS)
    private let horizontalPadding: CGFloat = 12
    private let verticalPadding: CGFloat = 8
    #else
    private let horizontalPadding: CGFloat = 32
    private let verticalPadding: CGFloat = 16
    #endif

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        return text
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()

            ScrollView {
                ZStack {
                    Color.clear
                        .containerRelativeFrame(.vertical)
                    VStack(spacing: 16) {
                        Group {
                            if let customTitle = Self.nonEmpty(title) {
                                Text(verbatim: customTitle)
                            } else {
                                Text("Update Required")
                            }
                        }
                        #if os(watchOS)
                        .font(.headline)
                        #else
                        .font(.title2.bold())
                        #endif
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)

                        Group {
                            if let customMessage = Self.nonEmpty(message) {
                                Text(verbatim: customMessage)
                            } else {
                                Text("This version is no longer supported.")
                            }
                        }
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 480)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, verticalPadding)
                    .frame(maxWidth: .infinity)
                    #if os(tvOS)
                    .focusable(onUpdate == nil)
                    #endif
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let onUpdate {
                    #if os(watchOS)
                    let minHeight: CGFloat = 40
                    #else
                    let minHeight: CGFloat = 44
                    #endif
                    #if os(macOS) || os(tvOS)
                    let maxButtonWidth: CGFloat? = 320
                    #else
                    let maxButtonWidth: CGFloat? = 400
                    #endif
                    Button(action: onUpdate) {
                        Text("Update")
                            .frame(maxWidth: maxButtonWidth ?? .infinity, minHeight: minHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    #if !os(watchOS)
                    .controlSize(.large)
                    #endif
                    .accessibilityHint("Opens the update page in your browser or App Store")
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, verticalPadding)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if !os(tvOS)
            .contentShape(Rectangle())
            #endif
        }
    }
}
#endif
