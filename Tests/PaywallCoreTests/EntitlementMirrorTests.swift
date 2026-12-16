//
//  EntitlementMirrorTests.swift
//  PaywallCoreTests
//

import Foundation
import PaywallCore
import Testing

@Suite("EntitlementMirror")
struct EntitlementMirrorTests {
    private static let trialStart = Date(timeIntervalSince1970: 1_700_000_000)
    private static let trialEnd = Date(timeIntervalSince1970: 1_701_209_600)

    @Test("init(snapshot:) projects free, trial, and paid EntitlementSnapshot states")
    func snapshotProjection() {
        let freeMirror = EntitlementMirror(snapshot: .free)
        #expect(freeMirror.isUnlocked == false)
        #expect(freeMirror.trialEndsAt == nil)

        let activeTrial = EntitlementSnapshot(
            trial: .active(startedAt: Self.trialStart, expiresAt: Self.trialEnd)
        )
        let activeTrialMirror = EntitlementMirror(snapshot: activeTrial)
        #expect(activeTrialMirror.isUnlocked == false)
        #expect(activeTrialMirror.trialEndsAt == Self.trialEnd)

        // Native StoreKit intro trial sets isPro = true while trial is active; isPaid remains false.
        let nativeIntroTrial = EntitlementSnapshot(
            isPro: true,
            hasPermanentLicense: false,
            trial: .active(startedAt: Self.trialStart, expiresAt: Self.trialEnd)
        )
        let nativeIntroMirror = EntitlementMirror(snapshot: nativeIntroTrial)
        #expect(nativeIntroMirror.isUnlocked == false)
        #expect(nativeIntroMirror.trialEndsAt == Self.trialEnd)

        let expiredTrial = EntitlementSnapshot(trial: .expired(endedAt: Self.trialEnd))
        let expiredTrialMirror = EntitlementMirror(snapshot: expiredTrial)
        #expect(expiredTrialMirror.isUnlocked == false)
        #expect(expiredTrialMirror.trialEndsAt == Self.trialEnd)

        let paidSnapshots: [EntitlementSnapshot] = [
            EntitlementSnapshot(isPro: true),
            EntitlementSnapshot(isPro: true, trial: .expired(endedAt: Self.trialEnd)),
            EntitlementSnapshot(isInBillingGracePeriod: true),
            EntitlementSnapshot(isInBillingGracePeriod: true, trial: .expired(endedAt: Self.trialEnd)),
            EntitlementSnapshot(hasPermanentLicense: true),
            EntitlementSnapshot(
                hasPermanentLicense: true,
                trial: .active(startedAt: Self.trialStart, expiresAt: Self.trialEnd)
            ),
            EntitlementSnapshot(hasPermanentLicense: true, trial: .expired(endedAt: Self.trialEnd)),
        ]
        for snapshot in paidSnapshots {
            let mirror = EntitlementMirror(snapshot: snapshot)
            #expect(mirror.isUnlocked == true)
            #expect(mirror.trialEndsAt == nil)
        }
    }

    @Test("direct initializer preserves explicit fields and defaults trialEndsAt to nil")
    func directInitializer() {
        let unlockedDefault = EntitlementMirror(isUnlocked: true)
        #expect(unlockedDefault == EntitlementMirror(isUnlocked: true, trialEndsAt: nil))

        let unlockedWithDate = EntitlementMirror(isUnlocked: true, trialEndsAt: Self.trialEnd)
        #expect(unlockedWithDate.isUnlocked == true)
        #expect(unlockedWithDate.trialEndsAt == Self.trialEnd)

        let lockedWithDate = EntitlementMirror(isUnlocked: false, trialEndsAt: Self.trialEnd)
        #expect(lockedWithDate.isUnlocked == false)
        #expect(lockedWithDate.trialEndsAt == Self.trialEnd)
    }

    @Test("hasAccess(at:) enforces strict < boundary on trialEndsAt and ignores deadline when unlocked")
    func hasAccessBoundaries() {
        let locked = EntitlementMirror(isUnlocked: false, trialEndsAt: nil)
        #expect(locked.hasAccess(at: .distantPast) == false)
        #expect(locked.hasAccess(at: Self.trialStart) == false)
        #expect(locked.hasAccess(at: .distantFuture) == false)

        let trial = EntitlementMirror(isUnlocked: false, trialEndsAt: Self.trialEnd)
        #expect(trial.hasAccess(at: .distantPast) == true)
        #expect(trial.hasAccess(at: Self.trialStart) == true)
        #expect(trial.hasAccess(at: Self.trialEnd.addingTimeInterval(-1)) == true)
        #expect(trial.hasAccess(at: Self.trialEnd.addingTimeInterval(-0.001)) == true)
        #expect(trial.hasAccess(at: Self.trialEnd) == false)
        #expect(trial.hasAccess(at: Self.trialEnd.addingTimeInterval(0.001)) == false)
        #expect(trial.hasAccess(at: Self.trialEnd.addingTimeInterval(60)) == false)
        #expect(trial.hasAccess(at: .distantFuture) == false)

        let unlocked = EntitlementMirror(isUnlocked: true, trialEndsAt: nil)
        #expect(unlocked.hasAccess(at: .distantPast) == true)
        #expect(unlocked.hasAccess(at: Self.trialEnd) == true)
        #expect(unlocked.hasAccess(at: .distantFuture) == true)

        // Direct or externally decoded mirror with isUnlocked == true grants access past trialEndsAt.
        let unlockedWithStaleTrial = EntitlementMirror(isUnlocked: true, trialEndsAt: Self.trialEnd)
        #expect(unlockedWithStaleTrial.hasAccess(at: Self.trialStart) == true)
        #expect(unlockedWithStaleTrial.hasAccess(at: Self.trialEnd) == true)
        #expect(unlockedWithStaleTrial.hasAccess(at: Self.trialEnd.addingTimeInterval(3_600)) == true)
    }

    @Test("nextTransitionDate(after:) returns trialEndsAt only for locked mirrors strictly before expiry")
    func nextTransitionDateBoundaries() {
        let locked = EntitlementMirror(isUnlocked: false, trialEndsAt: nil)
        #expect(locked.nextTransitionDate(after: .distantPast) == nil)
        #expect(locked.nextTransitionDate(after: Self.trialStart) == nil)

        let trial = EntitlementMirror(isUnlocked: false, trialEndsAt: Self.trialEnd)
        #expect(trial.nextTransitionDate(after: .distantPast) == Self.trialEnd)
        #expect(trial.nextTransitionDate(after: Self.trialStart) == Self.trialEnd)
        #expect(trial.nextTransitionDate(after: Self.trialEnd.addingTimeInterval(-1)) == Self.trialEnd)
        #expect(trial.nextTransitionDate(after: Self.trialEnd.addingTimeInterval(-0.001)) == Self.trialEnd)
        #expect(trial.nextTransitionDate(after: Self.trialEnd) == nil)
        #expect(trial.nextTransitionDate(after: Self.trialEnd.addingTimeInterval(0.001)) == nil)
        #expect(trial.nextTransitionDate(after: .distantFuture) == nil)

        // Stepping directly to the scheduled transition revokes access and leaves no further transition.
        let stepDownDate = trial.nextTransitionDate(after: Self.trialStart)
        #expect(stepDownDate == Self.trialEnd)
        if let stepDownDate {
            #expect(trial.hasAccess(at: Self.trialStart) == true)
            #expect(trial.hasAccess(at: stepDownDate) == false)
            #expect(trial.nextTransitionDate(after: stepDownDate) == nil)
        }

        let unlocked = EntitlementMirror(isUnlocked: true, trialEndsAt: nil)
        #expect(unlocked.nextTransitionDate(after: Self.trialStart) == nil)

        let unlockedWithFutureTrial = EntitlementMirror(isUnlocked: true, trialEndsAt: Self.trialEnd)
        #expect(unlockedWithFutureTrial.nextTransitionDate(after: Self.trialStart) == nil)
    }

    @Test("Equatable and Hashable deduplicate equivalent mirrors across snapshot transitions")
    func equatableAndHashableDeduplication() {
        let activeMirror = EntitlementMirror(
            snapshot: EntitlementSnapshot(
                trial: .active(startedAt: Self.trialStart, expiresAt: Self.trialEnd),
                source: .cacheSeed
            )
        )
        let expiredMirror = EntitlementMirror(
            snapshot: EntitlementSnapshot(
                trial: .expired(endedAt: Self.trialEnd),
                source: .live
            )
        )
        #expect(activeMirror == expiredMirror)

        let proMirror = EntitlementMirror(snapshot: EntitlementSnapshot(isPro: true, source: .cache))
        let lifetimeMirror = EntitlementMirror(
            snapshot: EntitlementSnapshot(
                hasPermanentLicense: true,
                trial: .expired(endedAt: Self.trialEnd),
                source: .live
            )
        )
        #expect(proMirror == lifetimeMirror)

        let freeMirror = EntitlementMirror(snapshot: .free)
        let distinctMirrors: Set<EntitlementMirror> = [
            activeMirror,
            expiredMirror,
            proMirror,
            lifetimeMirror,
            freeMirror,
        ]
        #expect(distinctMirrors.count == 3)
        #expect(activeMirror != freeMirror)
        #expect(activeMirror != proMirror)
        #expect(freeMirror != proMirror)
    }

    @Test(
        "Codable round-trips with default JSONEncoder/JSONDecoder across all states",
        arguments: [
            EntitlementMirror(isUnlocked: false, trialEndsAt: nil),
            EntitlementMirror(isUnlocked: false, trialEndsAt: Date(timeIntervalSince1970: 1_701_209_600)),
            EntitlementMirror(isUnlocked: true, trialEndsAt: nil),
            EntitlementMirror(isUnlocked: true, trialEndsAt: Date(timeIntervalSince1970: 1_701_209_600)),
        ]
    )
    func codableDefaultRoundTrip(original: EntitlementMirror) throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let data = try encoder.encode(original)
        let decoded = try decoder.decode(EntitlementMirror.self, from: data)
        #expect(decoded == original)
    }

    @Test("Codable keeps minimal JSON schema and interoperates with standalone extension structs")
    func minimalJSONSchemaAndExtensionInterop() throws {
        struct StandaloneExtensionMirror: Codable, Equatable {
            let isUnlocked: Bool
            let trialEndsAt: Date?
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let trialMirror = EntitlementMirror(isUnlocked: false, trialEndsAt: Self.trialEnd)
        let trialData = try encoder.encode(trialMirror)
        let trialObject = try #require(
            JSONSerialization.jsonObject(with: trialData) as? [String: Any]
        )
        #expect(Set(trialObject.keys) == ["isUnlocked", "trialEndsAt"])

        let decodedByExtension = try decoder.decode(StandaloneExtensionMirror.self, from: trialData)
        #expect(decodedByExtension == StandaloneExtensionMirror(isUnlocked: false, trialEndsAt: Self.trialEnd))

        let reencodedByExtension = try encoder.encode(decodedByExtension)
        let decodedByPaywallCore = try decoder.decode(EntitlementMirror.self, from: reencodedByExtension)
        #expect(decodedByPaywallCore == trialMirror)

        let unlockedMirror = EntitlementMirror(isUnlocked: true, trialEndsAt: nil)
        let unlockedData = try encoder.encode(unlockedMirror)
        let unlockedObject = try #require(
            JSONSerialization.jsonObject(with: unlockedData) as? [String: Any]
        )
        #expect(Set(unlockedObject.keys) == ["isUnlocked"])

        let omittedField = try JSONDecoder().decode(
            EntitlementMirror.self,
            from: Data(#"{"isUnlocked":false}"#.utf8)
        )
        #expect(omittedField == EntitlementMirror(isUnlocked: false, trialEndsAt: nil))

        let explicitNull = try JSONDecoder().decode(
            EntitlementMirror.self,
            from: Data(#"{"isUnlocked":true,"trialEndsAt":null}"#.utf8)
        )
        #expect(explicitNull == EntitlementMirror(isUnlocked: true, trialEndsAt: nil))

        let secondsDecoder = JSONDecoder()
        secondsDecoder.dateDecodingStrategy = .secondsSince1970
        let numericDate = try secondsDecoder.decode(
            EntitlementMirror.self,
            from: Data(#"{"isUnlocked":false,"trialEndsAt":1701209600}"#.utf8)
        )
        #expect(numericDate == trialMirror)

        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(EntitlementMirror.self, from: Data(#"{}"#.utf8))
        }
    }
}
