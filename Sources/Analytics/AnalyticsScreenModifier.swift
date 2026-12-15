//
//  AnalyticsScreenModifier.swift
//  Analytics
//
//  SwiftUI view modifier for declarative screen-view analytics tracking.
//

#if canImport(SwiftUI)
import Foundation
public import SwiftUI

extension View {
    /// Tracks a screen view via `client` when this view appears or updates while
    /// mounted, and pops the screen stack entry when it disappears so dismissing
    /// a modal presentation restores the underlying screen.
    public func trackScreen(
        _ name: String,
        properties: [String: AnalyticsValue] = [:],
        client: AnalyticsClient
    ) -> some View {
        modifier(
            TrackScreenModifier(
                client: client,
                name: name,
                properties: properties
            )
        )
    }
}

private struct TrackScreenModifier: ViewModifier {
    let client: AnalyticsClient
    let name: String
    let properties: [String: AnalyticsValue]

    @SwiftUI.State private var gate = ScreenVisibilityGate()
    @SwiftUI.State private var activeClientExit: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        let clientID = client.instanceID
        let trigger = ScreenTrigger(
            clientID: clientID,
            name: name,
            properties: properties
        )
        content
            .onAppear {
                let previousClientID = gate.activeTrigger?.clientID
                guard
                    let entry = gate.onAppear(
                        clientID: clientID,
                        name: name,
                        properties: properties
                    )
                else { return }
                if let previousClientID, previousClientID != clientID {
                    activeClientExit?()
                }
                activeClientExit = makeExitHandler(for: client, screenID: entry.id)
                client.screenEntered(id: entry.id, entry.name, properties: entry.properties)
            }
            .onDisappear {
                guard let exitedID = gate.onDisappear() else { return }
                if let exit = activeClientExit {
                    exit()
                    activeClientExit = nil
                } else {
                    client.screenExited(id: exitedID)
                }
            }
            .onChange(of: trigger) { old, next in
                guard let entry = gate.onChange(trigger: next) else { return }
                if old.clientID != next.clientID {
                    activeClientExit?()
                }
                activeClientExit = makeExitHandler(for: client, screenID: entry.id)
                client.screenEntered(id: entry.id, entry.name, properties: entry.properties)
            }
    }

    private func makeExitHandler(
        for targetClient: AnalyticsClient,
        screenID: UUID
    ) -> @MainActor () -> Void {
        { [weak targetClient] in
            targetClient?.screenExited(id: screenID)
        }
    }
}

struct ScreenVisibilityGate: Equatable {
    private(set) var screenID: UUID
    private(set) var isVisible = false
    private(set) var activeTrigger: ScreenTrigger?
    private var hasAppearedOnce = false

    init(screenID: UUID = UUID()) {
        self.screenID = screenID
    }

    mutating func onAppear(
        clientID: UUID,
        name: String,
        properties: [String: AnalyticsValue]
    ) -> (id: UUID, name: String, properties: [String: AnalyticsValue])? {
        let nextTrigger = ScreenTrigger(clientID: clientID, name: name, properties: properties)
        if isVisible {
            guard activeTrigger != nextTrigger else { return nil }
        } else if hasAppearedOnce {
            screenID = UUID()
        }
        hasAppearedOnce = true
        isVisible = true
        activeTrigger = nextTrigger
        return (id: screenID, name: name, properties: properties)
    }

    mutating func onDisappear() -> UUID? {
        guard isVisible else { return nil }
        isVisible = false
        activeTrigger = nil
        return screenID
    }

    mutating func onChange(
        trigger: ScreenTrigger
    ) -> (id: UUID, name: String, properties: [String: AnalyticsValue])? {
        guard isVisible, trigger != activeTrigger else { return nil }
        if activeTrigger?.clientID != trigger.clientID {
            screenID = UUID()
        }
        activeTrigger = trigger
        return (id: screenID, name: trigger.name, properties: trigger.properties)
    }
}

struct ScreenTrigger: Equatable {
    let clientID: UUID
    let name: String
    let properties: [String: AnalyticsValue]
}
#endif
