//
//  RecordingAnalyticsService.swift
//  Analytics
//

internal import HeirloomSupport

/// Analytics service that records every call it receives, for previews and tests.
///
/// > Warning: The log grows without limit, so this is not a production
/// > service. It emits a fault log at init in Release builds.
public actor RecordingAnalyticsService: AnalyticsService {
    /// One recorded call.
    public enum Call: Sendable, Equatable, Hashable {
        /// `track(_:)` with its event.
        case track(AnalyticsEvent)
        /// `identify(userID:properties:)` with its arguments.
        case identify(userID: String, properties: [String: AnalyticsValue])
        /// `alias(newID:previousID:)` with its arguments.
        case alias(newID: String, previousID: String?)
        /// `reset()`.
        case reset
        /// `flush()`.
        case flush
        /// ``RecordingAnalyticsService/setOptedOut(_:)``, the consent hook.
        case setOptedOut(Bool)
    }

    /// The arguments of one `identify(userID:properties:)` call.
    public struct IdentifyCall: Sendable, Equatable, Hashable {
        /// The user ID passed to `identify`.
        public let userID: String
        /// The people properties passed to `identify`.
        public let properties: [String: AnalyticsValue]

        /// Creates a record, e.g. as the expected value in an assertion.
        public init(userID: String, properties: [String: AnalyticsValue] = [:]) {
            self.userID = userID
            self.properties = properties
        }
    }

    /// The arguments of one `alias(newID:previousID:)` call.
    public struct AliasCall: Sendable, Equatable, Hashable {
        /// The new ID passed to `alias`.
        public let newID: String
        /// The previous ID passed to `alias`, or `nil`.
        public let previousID: String?

        /// Creates a record, e.g. as the expected value in an assertion.
        public init(newID: String, previousID: String? = nil) {
            self.newID = newID
            self.previousID = previousID
        }
    }

    /// Every call received, in arrival order.
    public private(set) var calls: [Call] = []

    /// The event of every `track(_:)` call, in arrival order.
    public var trackedEvents: [AnalyticsEvent] {
        calls.compactMap {
            if case .track(let event) = $0 { event } else { nil }
        }
    }

    /// Every `identify(userID:properties:)` call, in arrival order.
    public var identifyCalls: [IdentifyCall] {
        calls.compactMap {
            if case .identify(let userID, let properties) = $0 {
                IdentifyCall(userID: userID, properties: properties)
            } else {
                nil
            }
        }
    }

    /// Every `alias(newID:previousID:)` call, in arrival order.
    public var aliasCalls: [AliasCall] {
        calls.compactMap {
            if case .alias(let newID, let previousID) = $0 {
                AliasCall(newID: newID, previousID: previousID)
            } else {
                nil
            }
        }
    }

    /// The number of `reset()` calls.
    public var resetCount: Int {
        calls.count(where: { $0 == .reset })
    }

    /// The number of `flush()` calls.
    public var flushCount: Int {
        calls.count(where: { $0 == .flush })
    }

    /// Names of all tracked events, in arrival order.
    public var eventNames: [String] {
        trackedEvents.map(\.name)
    }

    /// Every `identify(userID:properties:)` user ID, in arrival order.
    public var identifiedUserIDs: [String] {
        identifyCalls.map(\.userID)
    }

    /// All tracked events matching `name`, in arrival order.
    public func events(named name: String) -> [AnalyticsEvent] {
        trackedEvents.filter { $0.name == name }
    }

    /// The most recently tracked event matching `name`, or `nil`.
    public func lastEvent(named name: String) -> AnalyticsEvent? {
        trackedEvents.last { $0.name == name }
    }

    /// Creates an empty recorder.
    public init() {
        #if !DEBUG
        KitLogger(subsystem: "com.heirloomlogic.core", category: "analytics").fault(
            """
            RecordingAnalyticsService active in a Release build. It keeps every \
            analytics call in memory and sends nothing. Replace it with a real \
            AnalyticsService before App Store submission.
            """
        )
        #endif
    }

    /// Records the call.
    public func track(_ event: AnalyticsEvent) async {
        calls.append(.track(event))
    }

    /// Records the call.
    public func identify(userID: String, properties: [String: AnalyticsValue]) async {
        calls.append(.identify(userID: userID, properties: properties))
    }

    /// Records the call.
    public func alias(newID: String, previousID: String?) async {
        calls.append(.alias(newID: newID, previousID: previousID))
    }

    /// Records the call.
    public func reset() async {
        calls.append(.reset)
    }

    /// Records the call.
    public func flush() async {
        calls.append(.flush)
    }

    /// Records a consent change alongside service calls.
    public func setOptedOut(_ optedOut: Bool) async {
        calls.append(.setOptedOut(optedOut))
    }

    /// Clears all recorded calls so tests can isolate phases.
    public func clear() {
        calls.removeAll()
    }
}
