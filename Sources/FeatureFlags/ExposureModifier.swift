//
//  ExposureModifier.swift
//  FeatureFlags
//

#if canImport(SwiftUI)
import Foundation
public import SwiftUI

extension View {
    /// Records an exposure for the given variant flag when this view appears
    /// and whenever evaluation-relevant state changes while mounted.
    public func recordsExposure<Variant>(
        of flag: VariantFlag<Variant>,
        bucketingID: String? = nil,
        controller: FeatureFlagsController
    ) -> some View where Variant: RawRepresentable & Sendable, Variant.RawValue == String {
        modifier(
            ExposureModifier(
                controller: controller,
                flagKey: flag.key,
                bucketingID: bucketingID,
                record: { controller.recordExposure(of: flag, bucketingID: bucketingID) }
            )
        )
    }

    /// Records an exposure for a boolean flag when this view appears and
    /// whenever evaluation-relevant state changes while mounted.
    public func recordsExposure(
        of flag: BoolFlag,
        bucketingID: String? = nil,
        controller: FeatureFlagsController
    ) -> some View {
        modifier(
            ExposureModifier(
                controller: controller,
                flagKey: flag.key,
                bucketingID: bucketingID,
                record: { controller.recordExposure(of: flag, bucketingID: bucketingID) }
            )
        )
    }

    /// Records an exposure for a scalar value flag when this view appears and
    /// whenever evaluation-relevant state changes while mounted.
    public func recordsExposure<Value: FlagScalar>(
        of flag: ValueFlag<Value>,
        controller: FeatureFlagsController
    ) -> some View {
        modifier(
            ExposureModifier(
                controller: controller,
                flagKey: flag.key,
                bucketingID: nil,
                record: { controller.recordExposure(of: flag) }
            )
        )
    }
}

struct ExposureTrigger: Equatable {
    let controllerID: UUID
    let flagKey: String
    let scopedDefinition: FlagDefinition?
    let scopedOverride: FlagValue?
    let effectiveBucketingID: String
    let exposureEpoch: UInt64
}

struct ExposureVisibilityGate: Equatable {
    private(set) var isVisible = false
    private(set) var activeTrigger: ExposureTrigger?

    mutating func onAppear(trigger: ExposureTrigger) -> Bool {
        isVisible = true
        guard activeTrigger != trigger else { return false }
        activeTrigger = trigger
        return true
    }

    mutating func onDisappear() {
        isVisible = false
        activeTrigger = nil
    }

    mutating func onChange(trigger: ExposureTrigger) -> Bool {
        guard isVisible, activeTrigger != trigger else { return false }
        activeTrigger = trigger
        return true
    }
}

struct ExposureModifier: ViewModifier {
    let controller: FeatureFlagsController
    let flagKey: String
    let bucketingID: String?
    let record: @MainActor () -> Void

    @SwiftUI.State private var gate = ExposureVisibilityGate()

    func body(content: Content) -> some View {
        let trigger = Self.trigger(
            for: controller,
            flagKey: flagKey,
            bucketingID: bucketingID
        )
        content
            .onAppear {
                if gate.onAppear(trigger: trigger) {
                    record()
                }
            }
            .onDisappear {
                gate.onDisappear()
            }
            .onChange(of: trigger) { _, next in
                if gate.onChange(trigger: next) {
                    record()
                }
            }
    }

    static func trigger(
        for controller: FeatureFlagsController,
        flagKey: String,
        bucketingID: String?
    ) -> ExposureTrigger {
        let effectiveID = FlagEvaluator.normalizedIdentity(bucketingID) ?? controller.defaultBucketingID
        return ExposureTrigger(
            controllerID: controller.instanceID,
            flagKey: flagKey,
            scopedDefinition: controller.config.version == 1 ? controller.config.flags[flagKey] : nil,
            scopedOverride: controller.localOverrides[flagKey],
            effectiveBucketingID: effectiveID,
            exposureEpoch: controller.exposureEpoch
        )
    }
}
#endif
