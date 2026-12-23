//
//  ResilientPaywallServiceTests.swift
//  PaywallCoreTests
//

import Foundation
import KeyValueStorage
import Synchronization
import Testing

@testable import PaywallCore

@Suite("ResilientPaywallService")
struct ResilientPaywallServiceTests {
    // MARK: customerInfo

    @Test("successful read persists last-known-good and returns it")
    func successPersistsAndReturns() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(success: EntitlementSnapshot(isPro: true))
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = try await service.customerInfo()

        #expect(snapshot == EntitlementSnapshot(isPro: true))
        #expect(snapshot.source == .live)
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: true, hasPermanentLicense: false)
            ) == true
        )
    }

    @Test("permanent-license holder never degrades to free on transient failure")
    func permanentLicenseHolderNeverDegradesToFree() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: false, hasPermanentLicense: true), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)  // always fails
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 2)

        let snapshot = try await service.customerInfo()

        #expect(snapshot.hasPermanentLicense == true)
        #expect(snapshot.isPro == false)
        #expect(snapshot.source == .cache)
    }

    @Test("subscriber falls back to last-known-good on transient failure")
    func subscriberFallsBackToLastKnownGood() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = try await service.customerInfo()

        #expect(snapshot.isPro == true)
    }

    @Test("never-seen user surfaces the failure instead of masking it as free")
    func neverSeenUserThrows() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store)

        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
    }

    @Test("bounded retry recovers within the attempt budget")
    func boundedRetryRecoversWithinBudget() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(success: EntitlementSnapshot(isPro: true), failuresBeforeSuccess: 2)
        let service = ResilientPaywallService(
            base: base, store: store, maxAttempts: 3, retryBaseDelay: .milliseconds(1)
        )

        let snapshot = try await service.customerInfo()

        #expect(snapshot.isPro == true)
        #expect(base.customerInfoCallCount == 3)  // two failures, then success
    }

    @Test("retry is bounded by maxAttempts")
    func retryIsBounded() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, maxAttempts: 2, retryBaseDelay: .milliseconds(1)
        )

        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(base.customerInfoCallCount == 2)
    }

    @Test("backoff delays the retry")
    func backoffDelaysRetry() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(success: EntitlementSnapshot(isPro: true), failuresBeforeSuccess: 1)
        let service = ResilientPaywallService(
            base: base, store: store, maxAttempts: 2, retryBaseDelay: .milliseconds(50)
        )

        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try await service.customerInfo()
        }

        // Jitter is ±20 %, so the retry can come no sooner than 40 ms.
        #expect(elapsed >= .milliseconds(40))
        #expect(base.customerInfoCallCount == 2)
    }

    @Test("cancellation during backoff stops retrying and serves the cache")
    func cancellationStopsRetrying() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, maxAttempts: 3, retryBaseDelay: .seconds(60)
        )

        let read = Task { try await service.customerInfo() }
        defer { read.cancel() }
        // Wait for the first (failing) attempt, then cancel during the backoff.
        let deadline = ContinuousClock.now + .seconds(10)
        while base.customerInfoCallCount < 1 {
            try #require(
                ContinuousClock.now < deadline,
                "Timed out waiting for initial customerInfo attempt"
            )
            try await Task.sleep(for: .milliseconds(5))
        }
        read.cancel()

        let snapshot = try await read.value
        #expect(snapshot.isPro == true, "cancellation should fall through to the cache")
        #expect(base.customerInfoCallCount == 1, "no further attempts after cancellation")
    }

    // MARK: Staleness

    @Test("a fresh cache still vouches for isPro on total failure")
    func freshCacheServesIsPro() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false, cachedAt: Date(timeIntervalSinceNow: -3600)),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .milliseconds(1)
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == true)
    }

    @Test("a stale cache drops isPro but keeps the permanent license")
    func staleCacheDropsIsProKeepsLicense() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: true, cachedAt: Date(timeIntervalSinceNow: -73 * 3600)),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .milliseconds(1)
        )

        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == false, "subscriptions lapse — a stale cache must not vouch for one")
        #expect(snapshot.hasPermanentLicense == true, "lifetime purchases don't expire")
    }

    @Test("a stale subscription-only cache is a miss — the failure surfaces")
    func staleSubscriptionOnlyCacheThrows() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(
                isPro: true, hasPermanentLicense: false, cachedAt: Date(timeIntervalSinceNow: -73 * 3600)),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .milliseconds(1)
        )

        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
    }

    @Test("the stream does not seed from a stale subscription-only cache")
    func streamSkipsStaleSubscriptionSeed() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(
                isPro: true, hasPermanentLicense: false, cachedAt: Date(timeIntervalSinceNow: -73 * 3600)),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(streamSnapshots: [])
        let service = ResilientPaywallService(base: base, store: store)

        let received = await collect(service.customerInfoStream())
        #expect(received.isEmpty)
    }

    @Test("a cachedAt in the future counts as stale (clock rolled backward)")
    func futureCachedAtCountsAsStale() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(
                isPro: true, hasPermanentLicense: false, cachedAt: Date(timeIntervalSinceNow: 200 * 3600)),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .milliseconds(1)
        )

        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
    }

    @Test("a fresh live snapshot overwrites stale cache (genuine lapse honoured)")
    func freshSuccessOverwritesStaleCache() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: true), for: .lastKnownEntitlement)
        // The live read now reports the user as free — a genuine downgrade.
        let base = FlakyPaywallService(success: EntitlementSnapshot())
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = try await service.customerInfo()

        #expect(snapshot == EntitlementSnapshot())
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: false, hasPermanentLicense: false)
            ) == true
        )
    }

    // MARK: currentSnapshot

    @Test("currentSnapshot returns the cached entitlement when the live read fails")
    func currentSnapshotReturnsCachedWhenPresent() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = await service.currentSnapshot()

        #expect(snapshot.isPro == true)
    }

    @Test("currentSnapshot degrades to free for a genuinely-unknown user")
    func currentSnapshotDegradesToFreeForUnknownUser() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = await service.currentSnapshot()

        #expect(snapshot == EntitlementSnapshot())
    }

    // MARK: customerInfoStream

    @Test("stream seeds the last-known-good first so a flaky launch is not gated as free")
    func streamSeedsLastKnownGoodFirst() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        // Base stream emits nothing this launch (slow/silent read).
        let base = FlakyPaywallService(streamSnapshots: [])
        let service = ResilientPaywallService(base: base, store: store)

        let received = await collect(service.customerInfoStream())

        #expect(received.first == EntitlementSnapshot(isPro: true, source: .cacheSeed))
    }

    @Test("stream does not seed from cache when seedsFromCache is off")
    func streamDoesNotSeedWhenDisabled() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(streamSnapshots: [])
        let service = ResilientPaywallService(base: base, store: store, seedsFromCache: false)

        let received = await collect(service.customerInfoStream())

        #expect(received.isEmpty)
    }

    @Test("stream forwards live snapshots and persists each one")
    func streamForwardsAndPersistsLiveSnapshots() async throws {
        let store = InMemoryKeyValueStore()
        let live = [
            EntitlementSnapshot(isPro: false),
            EntitlementSnapshot(isPro: true),
            EntitlementSnapshot(isPro: true, hasPermanentLicense: true),
        ]
        let base = FlakyPaywallService(streamSnapshots: live)
        let service = ResilientPaywallService(base: base, store: store)

        let received = await collect(service.customerInfoStream())

        #expect(received == live)  // empty store → no seed, just the live values
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(live.last!)
            ) == true
        )
    }

    @Test("a live snapshot persisted in one session seeds the gate in the next")
    func liveSnapshotPersistedSeedsNextSession() async throws {
        let store = InMemoryKeyValueStore()

        // Session 1: a live pro snapshot streams in and is persisted.
        let session1 = ResilientPaywallService(
            base: FlakyPaywallService(streamSnapshots: [EntitlementSnapshot(isPro: true)]),
            store: store
        )
        _ = await collect(session1.customerInfoStream())

        // Session 2: a new decorator over the same store, whose live read fails,
        // still recovers the gate from the persisted last-known-good.
        let session2 = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: .max),
            store: store
        )
        let snapshot = try await session2.customerInfo()

        #expect(snapshot.isPro == true)
    }

    // MARK: clearCache

    @Test("clearing the cache forgets the previous account's entitlement")
    func clearCacheForgetsPreviousAccount() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: true), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 1)

        #expect(service.clearCache())

        #expect(store.value(.lastKnownEntitlement) == nil)
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(await collect(service.customerInfoStream()).isEmpty)
    }

    @Test("a locked keychain reads as a cache miss and leaves the stored entitlement intact")
    func lockedStoreIsAMissNotAnOverwrite() async throws {
        let store = LockableKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 1)

        store.isLocked = true
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(await collect(service.customerInfoStream()).isEmpty)

        store.isLocked = false
        #expect(try await service.customerInfo().isPro)
    }

    @Test("clearCache while locked suppresses fallback reads and clears store once unlocked")
    func clearCacheWhileLockedReconcilesOnUnlock() async throws {
        let store = LockableKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: true), for: .lastKnownEntitlement)
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 1)

        store.isLocked = true
        #expect(service.clearCache() == false)

        // While still locked, never leak the prior account.
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(await collect(service.customerInfoStream()).isEmpty)

        // Unlocking must reconcile the deferred clear instead of exposing stale data.
        store.isLocked = false
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(store.value(.lastKnownEntitlement) == nil)
        #expect(await collect(service.customerInfoStream()).isEmpty)
    }

    @Test("failed write while locked reconciles pending snapshot instead of leaking stale pre-lapse pro")
    func failedWriteWhileLockedReconcilesOnUnlock() async throws {
        let store = LockableKeyValueStore()
        store.setValue(CachedEntitlement(isPro: true, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = ScriptedPaywallService(results: [.success(EntitlementSnapshot(isPro: false))])
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 1)

        // Keychain locks before a genuine subscription lapse arrives.
        store.isLocked = true
        let liveLapse = try await service.customerInfo()
        #expect(liveLapse == EntitlementSnapshot(isPro: false))

        // While locked and offline, serve the pending lapse rather than throwing or granting pro.
        let offlineLocked = try await service.customerInfo()
        #expect(offlineLocked == EntitlementSnapshot(isPro: false, source: .cache))
        #expect(await collect(service.customerInfoStream()) == [EntitlementSnapshot(isPro: false, source: .cacheSeed)])

        // Once unlocked and still offline, reconcile the deferred write so stale pro cannot resurface.
        store.isLocked = false
        let offlineUnlocked = try await service.customerInfo()
        #expect(offlineUnlocked == EntitlementSnapshot(isPro: false, source: .cache))
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: false, hasPermanentLicense: false)
            ) == true
        )
    }

    @Test("failed write while locked for newly subscribed user persists once unlocked")
    func failedProWriteWhileLockedPersistsOnUnlock() async throws {
        let store = LockableKeyValueStore()
        let base = ScriptedPaywallService(results: [.success(EntitlementSnapshot(isPro: true))])
        let service = ResilientPaywallService(base: base, store: store, maxAttempts: 1)

        store.isLocked = true
        #expect(try await service.customerInfo().isPro)
        #expect(try await service.customerInfo() == EntitlementSnapshot(isPro: true, source: .cache))

        store.isLocked = false
        #expect(try await service.customerInfo() == EntitlementSnapshot(isPro: true, source: .cache))
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: true, hasPermanentLicense: false)
            ) == true
        )
    }

    // MARK: Clock skew and retry hardening

    @Test("minor backward clock skew within tolerance stays fresh while larger rollback is stale")
    func backwardClockSkewTolerance() async throws {
        let anchor = Date(timeIntervalSince1970: 1_000_000)
        let clock = Mutex(anchor)
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: true, cachedAt: anchor),
            for: .lastKnownEntitlement
        )
        let base = FlakyPaywallService(failuresBeforeSuccess: .max)
        let service = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )

        // 30s backward skew is within the 60s tolerance.
        clock.withLock { $0 = anchor.addingTimeInterval(-30) }
        let slightSkew = try await service.customerInfo()
        #expect(slightSkew.isPro == true)
        #expect(slightSkew.hasPermanentLicense == true)

        // 2h backward rollback (still < 72h maxCacheAge) must count as stale for isPro.
        clock.withLock { $0 = anchor.addingTimeInterval(-7_200) }
        let rolledBack = try await service.customerInfo()
        #expect(rolledBack.isPro == false)
        #expect(rolledBack.hasPermanentLicense == true)
    }

    @Test("backoffDelay clamps negative delays and large retry exponents without overflow")
    func backoffDelayClamping() {
        let base = FlakyPaywallService()
        let store = InMemoryKeyValueStore()

        let negative = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .seconds(-5)
        )
        #expect(negative.backoffDelay(beforeAttempt: 2) == .zero)
        #expect(negative.backoffDelay(beforeAttempt: 10) == .zero)

        let huge = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .seconds(Int64.max / 2)
        )
        let capped = huge.backoffDelay(beforeAttempt: 1_000)
        #expect(capped >= .zero)
        #expect(capped <= .seconds(1e12))

        let standard = ResilientPaywallService(
            base: base, store: store, retryBaseDelay: .milliseconds(100)
        )
        let maxAttemptDelay = standard.backoffDelay(beforeAttempt: Int.max)
        #expect(maxAttemptDelay >= .zero)
        #expect(maxAttemptDelay <= .seconds(1e12))
    }

    // MARK: restorePurchases

    @Test("a successful restore persists the snapshot")
    func restoreSuccessPersists() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(success: EntitlementSnapshot(hasPermanentLicense: true))
        let service = ResilientPaywallService(base: base, store: store)

        let snapshot = try await service.restorePurchases()

        #expect(snapshot.hasPermanentLicense == true)
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: false, hasPermanentLicense: true)
            ) == true
        )
    }

    @Test("a failed restore rethrows and leaves the cache untouched")
    func restoreFailureRethrows() async throws {
        let store = InMemoryKeyValueStore()
        let base = FlakyPaywallService(restoreShouldFail: true)
        let service = ResilientPaywallService(base: base, store: store)

        await #expect(throws: (any Error).self) {
            _ = try await service.restorePurchases()
        }
        #expect(store.value(.lastKnownEntitlement) == nil)
    }

    @Test("a cancelled restore throws CancellationError and does not overwrite the cache")
    func restoreCancellationThrowsAndPreservesCache() async throws {
        let store = InMemoryKeyValueStore()
        store.setValue(CachedEntitlement(isPro: false, hasPermanentLicense: false), for: .lastKnownEntitlement)
        let base = CancellingRestoreService()
        defer { Task { await base.releaseAll() } }
        let service = ResilientPaywallService(base: base, store: store)

        let task = Task { try await service.restorePurchases() }
        defer { task.cancel() }
        try await base.waitForRestore()
        task.cancel()
        await base.finishRestore(snapshot: EntitlementSnapshot(isPro: true))

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(
            store.value(.lastKnownEntitlement)?.hasSameEntitlement(
                as: CachedEntitlement(isPro: false, hasPermanentLicense: false)
            ) == true
        )
    }

    @Test("expired cached native introductory trial drops isPro when offline without permanent license")
    func expiredCachedNativeIntroTrialDropsPro() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let end = start.addingTimeInterval(3600)
        let clock = Mutex(end.addingTimeInterval(10))
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(
                isPro: true,
                hasPermanentLicense: false,
                trial: .active(startedAt: start, expiresAt: end),
                cachedAt: end.addingTimeInterval(-60)
            ),
            for: .lastKnownEntitlement
        )

        let service = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: .max),
            store: store,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )

        let offline = try await service.customerInfo()
        #expect(offline.isPro == false)
        #expect(offline.isPaid == false)
        #expect(offline.isGateSatisfied == false)
        #expect(offline.trial == .expired(endedAt: end))
    }

    @Test(
        "CachedEntitlement Equatable compares cachedAt, while undecodable cache clears without deleting unreadable items"
    )
    func cachedEntitlementEquatableAndLookupHandling() async throws {
        let earlier = CachedEntitlement(
            isPro: true,
            hasPermanentLicense: false,
            isInBillingGracePeriod: true,
            cachedAt: Date(timeIntervalSince1970: 100)
        )
        let later = CachedEntitlement(
            isPro: true,
            hasPermanentLicense: false,
            isInBillingGracePeriod: true,
            cachedAt: Date(timeIntervalSince1970: 200)
        )
        #expect(earlier != later)
        #expect(earlier.hasSameEntitlement(as: later))

        // Corrupt JSON payload is removed on lookup; unreadable Keychain item is preserved.
        let store = InMemoryKeyValueStore([KVKey.lastKnownEntitlement.name: Data("corrupt".utf8)])
        let service = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: .max),
            store: store,
            maxAttempts: 1,
            now: { later.cachedAt }
        )
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(!store.contains(.lastKnownEntitlement))

        store.setValue(later, for: .lastKnownEntitlement)
        store.setUnreadable(true, for: .lastKnownEntitlement)
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        store.setUnreadable(false, for: .lastKnownEntitlement)
        #expect(store.contains(.lastKnownEntitlement))
        let recovered = try await service.customerInfo()
        #expect(recovered.isInBillingGracePeriod == true)
    }

    @Test("clearCache removes stored entitlement, forwards to base service, and requires both to succeed")
    func clearCacheForwardsToBaseAndRequiresBothToSucceed() async throws {
        let store = LockableKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false),
            for: .lastKnownEntitlement
        )
        let spy = ClearCacheSpyPaywallService(clearCacheResult: true)
        let service = ResilientPaywallService(base: spy, store: store)

        #expect(service.clearCache() == true)
        #expect(spy.clearCacheCount == 1)
        #expect(!store.contains(.lastKnownEntitlement))

        // Base returning false fails clearCache() even when store removal succeeds.
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false),
            for: .lastKnownEntitlement
        )
        let failingBase = ClearCacheSpyPaywallService(clearCacheResult: false)
        let serviceWithFailingBase = ResilientPaywallService(base: failingBase, store: store)
        #expect(serviceWithFailingBase.clearCache() == false)
        #expect(failingBase.clearCacheCount == 1)
        #expect(!store.contains(.lastKnownEntitlement))

        // Locked store fails clearCache() while still forwarding clearCache() to base.
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false),
            for: .lastKnownEntitlement
        )
        store.isLocked = true
        #expect(service.clearCache() == false)
        #expect(spy.clearCacheCount == 2)
    }

    @Test("lastSeenAt advances throttled offline and rejects clock rollback past lastSeenAt")
    func lastSeenAtAdvancesThrottledAndRejectsRollback() async throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(anchor)
        let store = WriteCountingSecureKeyValueStore()
        store.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false, cachedAt: anchor),
            for: .lastKnownEntitlement
        )
        store.resetWriteCount()

        let service = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: 10),
            store: store,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )

        // Advance < 30s write throttle: serves cache without rewriting lastSeenAt.
        clock.withLock { $0 = anchor.addingTimeInterval(20) }
        _ = try await service.customerInfo()
        #expect(store.writeCount(for: KVKey<CachedEntitlement>.lastKnownEntitlement.name) == 0)

        // Advance >= 30s write throttle: persists updated lastSeenAt high-water mark.
        clock.withLock { $0 = anchor.addingTimeInterval(100) }
        _ = try await service.customerInfo()
        #expect(store.writeCount(for: KVKey<CachedEntitlement>.lastKnownEntitlement.name) == 1)

        // New service instance with clock rewound to anchor + 10s (still >= cachedAt,
        // yet 90s before persisted lastSeenAt) must fail closed.
        let freshService = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: 10),
            store: store,
            maxAttempts: 1,
            now: { anchor.addingTimeInterval(10) }
        )
        do {
            _ = try await freshService.customerInfo()
            Issue.record("Expected clock rollback past lastSeenAt to fail closed")
        } catch let error as TestError {
            #expect(error == .boom)
        }
    }

    @Test("expired offline trial clears both isPro and billing grace period even with permanent license")
    func expiredOfflineTrialClearsIsProAndGraceWithPermanentLicense() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(600)
        let store = InMemoryKeyValueStore()
        store.setValue(
            CachedEntitlement(
                isPro: true,
                hasPermanentLicense: true,
                isInBillingGracePeriod: true,
                trial: .active(startedAt: start, expiresAt: end),
                cachedAt: start.addingTimeInterval(60)
            ),
            for: .lastKnownEntitlement
        )

        let service = ResilientPaywallService(
            base: FlakyPaywallService(failuresBeforeSuccess: 10),
            store: store,
            maxAttempts: 1,
            now: { end.addingTimeInterval(1) }
        )
        let snapshot = try await service.customerInfo()
        #expect(snapshot.isPro == false)
        #expect(snapshot.isInBillingGracePeriod == false)
        #expect(snapshot.hasPermanentLicense == true)
        #expect(snapshot.trial == .expired(endedAt: end))
    }

    @Test("fresh live write resets future high-water clock instead of poisoning later offline cache")
    func freshLiveWriteResetsPositiveClockSpikeHighWater() async throws {
        let realT0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(realT0.addingTimeInterval(10 * 86_400))  // +10 day positive spike
        let store = InMemoryKeyValueStore()
        let base = ScriptedPaywallService(results: [
            .success(EntitlementSnapshot(isPro: true)),
            .success(EntitlementSnapshot(isPro: true)),
            .failure(TestError.boom),
        ])
        let service = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )

        // First live write captures spiked timestamp.
        #expect(try await service.customerInfo().isPro == true)

        // Clock corrects back to real time and a second live read succeeds.
        clock.withLock { $0 = realT0 }
        #expect(try await service.customerInfo().isPro == true)
        let saved = try #require(store.value(.lastKnownEntitlement))
        #expect(saved.cachedAt == realT0)
        #expect(saved.lastSeenAt == realT0)

        // Subsequent offline launch at realT0 + 10s must still honor cached pro access.
        clock.withLock { $0 = realT0.addingTimeInterval(10) }
        #expect(try await service.customerInfo().isPro == true)
    }

    @Test("pending write reconciliation and PaywallController hydration advance lastSeenAt throttled")
    @MainActor
    func pendingWriteAndHydratedAdvanceLastSeenAt() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(t0)
        let lockable = LockableKeyValueStore()

        // 1. Offline pending .write reconciliation advances lastSeenAt once writeThrottle elapses.
        let base = ScriptedPaywallService(results: [
            .success(EntitlementSnapshot(isPro: true)),
            .failure(TestError.boom),
        ])
        let service = ResilientPaywallService(
            base: base,
            store: lockable,
            maxAttempts: 1,
            now: { clock.withLock { $0 } }
        )
        lockable.isLocked = true
        _ = try await service.customerInfo()  // queued in pendingSync as .write

        clock.withLock { $0 = t0.addingTimeInterval(100) }
        lockable.isLocked = false
        let recovered = try await service.customerInfo()
        #expect(recovered.isPro == true)
        let storedPending = lockable.lookup(.lastKnownEntitlement)
        if case .found(let cached) = storedPending {
            #expect(cached.lastSeenAt == t0.addingTimeInterval(100))
        } else {
            Issue.record("Expected cached entitlement to be persisted with updated lastSeenAt")
        }

        // 2. PaywallController(hydratedFrom:) advances lastSeenAt in storage when read throttle elapses.
        let hydratedStore = WriteCountingSecureKeyValueStore()
        hydratedStore.setValue(
            CachedEntitlement(isPro: true, hasPermanentLicense: false, cachedAt: t0),
            for: .lastKnownEntitlement
        )
        hydratedStore.resetWriteCount()

        let hydrated = PaywallController(
            service: MockPaywallService(),
            hydratedFrom: hydratedStore,
            now: t0.addingTimeInterval(100)
        )
        #expect(hydrated.isPro == true)
        #expect(hydratedStore.writeCount(for: KVKey<CachedEntitlement>.lastKnownEntitlement.name) == 1)
        #expect(hydratedStore.value(.lastKnownEntitlement)?.lastSeenAt == t0.addingTimeInterval(100))
    }

    @Test("customerInfo superseded during retry backoff throws EntitlementReadError.superseded")
    func customerInfoSupersededDuringBackoffThrowsSuperseded() async throws {
        struct TimeoutError: Error {}

        actor BackoffGate {
            private var sleepers: [UUID: CheckedContinuation<Void, any Error>] = [:]
            private var released = false
            private var sleepWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

            func wait() async throws {
                if released { return }
                let sleeperID = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        if released {
                            continuation.resume()
                            return
                        }
                        sleepers[sleeperID] = continuation
                        for sleepWaiter in sleepWaiters.values {
                            sleepWaiter.resume()
                        }
                        sleepWaiters.removeAll()
                    }
                } onCancel: {
                    Task { await self.cancelSleeper(id: sleeperID) }
                }
            }

            func waitUntilSleeping(timeout: Duration = .seconds(10)) async throws {
                if !sleepers.isEmpty || released { return }
                let waiterID = UUID()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await self.waitForSleeper(id: waiterID) }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        throw TimeoutError()
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            }

            private func waitForSleeper(id waiterID: UUID) async throws {
                if !sleepers.isEmpty || released { return }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        if !sleepers.isEmpty || released {
                            continuation.resume()
                            return
                        }
                        sleepWaiters[waiterID] = continuation
                    }
                } onCancel: {
                    Task { await self.cancelSleepWaiter(id: waiterID) }
                }
            }

            func release() {
                released = true
                for sleeper in sleepers.values {
                    sleeper.resume()
                }
                sleepers.removeAll()
                for sleepWaiter in sleepWaiters.values {
                    sleepWaiter.resume()
                }
                sleepWaiters.removeAll()
            }

            private func cancelSleeper(id sleeperID: UUID) {
                sleepers.removeValue(forKey: sleeperID)?.resume(throwing: CancellationError())
            }

            private func cancelSleepWaiter(id waiterID: UUID) {
                sleepWaiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
            }
        }

        final class FailingService: PaywallService {
            func customerInfo() async throws -> EntitlementSnapshot { throw TestError.boom }
            func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { AsyncStream { $0.finish() } }
            func restorePurchases() async throws -> EntitlementSnapshot { EntitlementSnapshot() }
        }

        let store = InMemoryKeyValueStore()
        let base = FailingService()
        let gate = BackoffGate()
        defer { Task { await gate.release() } }
        let service = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 2,
            retryBaseDelay: .milliseconds(80),
            sleep: { _ in try await gate.wait() }
        )

        let olderRead = Task { try await service.customerInfo() }
        defer { olderRead.cancel() }
        try await gate.waitUntilSleeping()
        _ = service.clearCache()
        await gate.release()

        do {
            _ = try await olderRead.value
            Issue.record("Expected EntitlementReadError.superseded")
        } catch let error as EntitlementReadError {
            #expect(error == .superseded)
        }
    }

    // MARK: recordEntitlement (purchase cache persistence)

    @Test("recordEntitlement enforces clearCache epoch fences, ignores non-live sources, and unfences new streams")
    func recordEntitlementEpochFencingAndStreamUnfencing() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = LockableKeyValueStore()
        let streamContinuations = Mutex<[AsyncStream<EntitlementSnapshot>.Continuation]>([])
        let base = MultiStreamPaywallService {
            AsyncStream { continuation in
                streamContinuations.withLock { $0.append(continuation) }
            }
        }
        let service = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 1,
            now: { now }
        )

        // Open stream 1 before clearCache (openedEpoch = 0).
        var iter1 = service.customerInfoStream().makeAsyncIterator()
        try await waitUntil { streamContinuations.withLock { $0.count } >= 1 }

        let preClearFence = service.captureCacheFence()
        #expect(service.isCacheFenceCurrent(preClearFence) == true)

        // Non-live snapshots do not populate the cache.
        #expect(service.recordEntitlement(EntitlementSnapshot(isPro: true, source: .cache), fence: preClearFence))
        #expect(store.value(.lastKnownEntitlement) == nil)
        #expect(service.recordEntitlement(EntitlementSnapshot(isPro: true, source: .cacheSeed), fence: preClearFence))
        #expect(store.value(.lastKnownEntitlement) == nil)

        // Live snapshot persists synchronously under matching fence.
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        #expect(service.recordEntitlement(paid, fence: preClearFence) == true)
        #expect(store.value(.lastKnownEntitlement)?.hasSameEntitlement(as: CachedEntitlement(paid)) == true)

        // Locked clearCache invalidates preClearFence and preserves pending .clear even if stale purchase arrives.
        store.isLocked = true
        #expect(service.clearCache() == false)
        #expect(service.isCacheFenceCurrent(preClearFence) == false)
        #expect(service.recordEntitlement(paid, fence: preClearFence) == false)

        store.isLocked = false
        await #expect(throws: (any Error).self) {
            _ = try await service.customerInfo()
        }
        #expect(store.value(.lastKnownEntitlement) == nil)

        // Open stream 2 after clearCache (openedEpoch = 1, still streamFenced until fresh live write).
        var iter2 = service.customerInfoStream().makeAsyncIterator()
        try await waitUntil { streamContinuations.withLock { $0.count } >= 2 }

        // A non-live snapshot under postClearFence must not unfence stream 2.
        let postClearFence = service.captureCacheFence()
        #expect(service.isCacheFenceCurrent(postClearFence) == true)
        #expect(service.recordEntitlement(EntitlementSnapshot(isPro: true, source: .cache), fence: postClearFence))
        let continuations = streamContinuations.withLock { $0 }
        continuations[1].yield(EntitlementSnapshot(isPro: true, source: .live))
        #expect(await iter2.next() == EntitlementSnapshot(isPro: true, source: .live))
        #expect(store.value(.lastKnownEntitlement) == nil)

        // A live post-clear purchase persists and unfences stream 2, while pre-clear stream 1 stays fenced.
        let postClearPaid = EntitlementSnapshot(isPro: true, hasPermanentLicense: false)
        #expect(service.recordEntitlement(postClearPaid, fence: postClearFence) == true)
        #expect(store.value(.lastKnownEntitlement)?.hasSameEntitlement(as: CachedEntitlement(postClearPaid)) == true)

        // Pre-clear stream 1 cannot overwrite the post-clear purchase.
        continuations[0].yield(EntitlementSnapshot(isPro: false, hasPermanentLicense: false, source: .live))
        #expect(await iter1.next() == EntitlementSnapshot(isPro: false, hasPermanentLicense: false, source: .live))
        #expect(store.value(.lastKnownEntitlement)?.hasSameEntitlement(as: CachedEntitlement(postClearPaid)) == true)

        // Post-clear stream 2 is unfenced and can persist subsequent live updates.
        let upgraded = EntitlementSnapshot(isPro: true, hasPermanentLicense: true, source: .live)
        continuations[1].yield(upgraded)
        #expect(await iter2.next() == upgraded)
        #expect(store.value(.lastKnownEntitlement)?.hasSameEntitlement(as: CachedEntitlement(upgraded)) == true)

        for continuation in continuations {
            continuation.finish()
        }
    }

    @Test("recordEntitlement supersedes older in-flight reads and restores and reconciles locked writes")
    func recordEntitlementSupersedesInFlightReadsAndRestoresAndReconcilesLockedStore() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = LockableKeyValueStore()
        let base = GatedReadAndRestoreService()
        defer { Task { await base.releaseAll() } }
        let service = ResilientPaywallService(
            base: base,
            store: store,
            maxAttempts: 1,
            now: { now }
        )

        // Start a slow customerInfo() and restorePurchases() before the purchase completes.
        let staleRead = Task { try await service.customerInfo() }
        let staleRestore = Task { try await service.restorePurchases() }
        try await base.waitForBoth()

        // Purchase completes while store is locked; pendingSync queues the write.
        let fence = service.captureCacheFence()
        let paid = EntitlementSnapshot(isPro: true, hasPermanentLicense: true)
        store.isLocked = true
        #expect(service.recordEntitlement(paid, fence: fence) == true)

        // Releasing stale .free read and restore must not clobber the persisted purchase.
        await base.finishAll(snapshot: .free)
        let readResult = try await staleRead.value
        let restoreResult = try await staleRestore.value
        #expect(readResult.hasPermanentLicense == true)
        #expect(readResult.source == .cache)
        #expect(restoreResult.hasPermanentLicense == true)
        #expect(restoreResult.source == .cache)

        // Once unlocked, offline read reconciles the pending purchase write into the store.
        store.isLocked = false
        let reconciled = try await service.customerInfo()
        #expect(reconciled.hasPermanentLicense == true)
        #expect(store.value(.lastKnownEntitlement)?.hasSameEntitlement(as: CachedEntitlement(paid)) == true)
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for condition")
        try await Task.sleep(for: .milliseconds(2))
    }
}

private struct MultiStreamPaywallService: PaywallService {
    let makeStream: @Sendable () -> AsyncStream<EntitlementSnapshot>
    func customerInfo() async throws -> EntitlementSnapshot { throw TestError.boom }
    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> { makeStream() }
    func restorePurchases() async throws -> EntitlementSnapshot { throw TestError.boom }
}

private actor GatedReadAndRestoreService: PaywallService {
    private var readContinuation: CheckedContinuation<EntitlementSnapshot, any Error>?
    private var restoreContinuation: CheckedContinuation<EntitlementSnapshot, any Error>?
    private var bothWaiter: CheckedContinuation<Void, any Error>?
    private var released = false

    func customerInfo() async throws -> EntitlementSnapshot {
        if released { throw TestError.boom }
        return try await withCheckedThrowingContinuation { continuation in
            if released {
                continuation.resume(throwing: TestError.boom)
                return
            }
            readContinuation = continuation
            resumeWaiterIfReady()
        }
    }

    nonisolated func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        if released { throw TestError.boom }
        return try await withCheckedThrowingContinuation { continuation in
            if released {
                continuation.resume(throwing: TestError.boom)
                return
            }
            restoreContinuation = continuation
            resumeWaiterIfReady()
        }
    }

    func waitForBoth() async throws {
        if readContinuation != nil, restoreContinuation != nil { return }
        if released { throw CancellationError() }
        try await withCheckedThrowingContinuation { continuation in
            if readContinuation != nil, restoreContinuation != nil {
                continuation.resume()
            } else if released {
                continuation.resume(throwing: CancellationError())
            } else {
                bothWaiter = continuation
            }
        }
    }

    func finishAll(snapshot: EntitlementSnapshot) {
        released = true
        readContinuation?.resume(returning: snapshot)
        readContinuation = nil
        restoreContinuation?.resume(returning: snapshot)
        restoreContinuation = nil
        bothWaiter?.resume()
        bothWaiter = nil
    }

    func releaseAll() {
        released = true
        readContinuation?.resume(throwing: CancellationError())
        readContinuation = nil
        restoreContinuation?.resume(throwing: CancellationError())
        restoreContinuation = nil
        bothWaiter?.resume(throwing: CancellationError())
        bothWaiter = nil
    }

    private func resumeWaiterIfReady() {
        if readContinuation != nil, restoreContinuation != nil {
            bothWaiter?.resume()
            bothWaiter = nil
        }
    }
}

// MARK: - Test fixtures

private enum TestError: Error {
    case boom
}

private final class ClearCacheSpyPaywallService: PaywallService {
    private let clearCacheResult: Bool
    private let clearCount = Mutex(0)

    init(clearCacheResult: Bool) {
        self.clearCacheResult = clearCacheResult
    }

    var clearCacheCount: Int { clearCount.withLock { $0 } }

    func customerInfo() async throws -> EntitlementSnapshot { EntitlementSnapshot() }

    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot { EntitlementSnapshot() }

    @discardableResult
    func clearCache() -> Bool {
        clearCount.withLock { $0 += 1 }
        return clearCacheResult
    }
}

/// Configurable `PaywallService` double: fails `customerInfo()` a set number of
/// times before succeeding (`.max` to always fail), emits a fixed list of stream
/// values, and can fail `restorePurchases()` on demand. Counts `customerInfo()`
/// calls so the retry budget can be asserted.
private final class FlakyPaywallService: PaywallService {
    let success: EntitlementSnapshot
    let failuresBeforeSuccess: Int
    let streamSnapshots: [EntitlementSnapshot]
    let restoreShouldFail: Bool
    private let callCount = Mutex(0)

    init(
        success: EntitlementSnapshot = EntitlementSnapshot(),
        failuresBeforeSuccess: Int = 0,
        streamSnapshots: [EntitlementSnapshot] = [],
        restoreShouldFail: Bool = false
    ) {
        self.success = success
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.streamSnapshots = streamSnapshots
        self.restoreShouldFail = restoreShouldFail
    }

    var customerInfoCallCount: Int { callCount.withLock { $0 } }

    func customerInfo() async throws -> EntitlementSnapshot {
        let attempt = callCount.withLock { count -> Int in
            count += 1
            return count
        }
        if attempt <= failuresBeforeSuccess { throw TestError.boom }
        return success
    }

    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        let snapshots = streamSnapshots
        return AsyncStream { continuation in
            for snapshot in snapshots {
                continuation.yield(snapshot)
            }
            continuation.finish()
        }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        if restoreShouldFail { throw TestError.boom }
        return success
    }
}

/// Mimics `KeychainKeyValueStore` before first unlock: while locked, reads
/// return `.unreadable` (as `errSecInteractionNotAllowed` does) and writes fail.
private final class LockableKeyValueStore: SecureKeyValueStore {
    private let backing = InMemoryKeyValueStore()
    private let locked = Mutex(false)

    var isLocked: Bool {
        get { locked.withLock { $0 } }
        set { locked.withLock { $0 = newValue } }
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        isLocked ? .unreadable : backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        isLocked ? false : backing.contains(key)
    }
}

private func collect(
    _ stream: AsyncStream<EntitlementSnapshot>
) async -> [EntitlementSnapshot] {
    var collected: [EntitlementSnapshot] = []
    for await snapshot in stream {
        collected.append(snapshot)
    }
    return collected
}

private final class ScriptedPaywallService: PaywallService {
    private let results: Mutex<[Result<EntitlementSnapshot, any Error>]>

    init(results: [Result<EntitlementSnapshot, any Error>]) {
        self.results = Mutex(results)
    }

    func customerInfo() async throws -> EntitlementSnapshot {
        let next = results.withLock { list -> Result<EntitlementSnapshot, any Error> in
            guard !list.isEmpty else { return .failure(TestError.boom) }
            return list.removeFirst()
        }
        return try next.get()
    }

    func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        try await customerInfo()
    }
}

private struct ResilientPaywallTimeoutError: Error {}

private actor CancellingRestoreService: PaywallService {
    private var isReleased = false
    private var pendingRestores: [CheckedContinuation<EntitlementSnapshot, any Error>] = []
    private var restoreWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func customerInfo() async throws -> EntitlementSnapshot { EntitlementSnapshot() }

    nonisolated func customerInfoStream() -> AsyncStream<EntitlementSnapshot> {
        AsyncStream { $0.finish() }
    }

    func restorePurchases() async throws -> EntitlementSnapshot {
        if isReleased { throw CancellationError() }
        return try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<EntitlementSnapshot, any Error>) in
            if isReleased {
                continuation.resume(throwing: CancellationError())
                return
            }
            pendingRestores.append(continuation)
            for waiter in restoreWaiters.values {
                waiter.resume()
            }
            restoreWaiters.removeAll()
        }
    }

    func waitForRestore(timeout: Duration = .seconds(10)) async throws {
        if !pendingRestores.isEmpty { return }
        if isReleased { throw CancellationError() }
        let waiterID = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.awaitRestore(id: waiterID) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ResilientPaywallTimeoutError()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func awaitRestore(id waiterID: UUID) async throws {
        if !pendingRestores.isEmpty { return }
        if isReleased { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled || isReleased {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !pendingRestores.isEmpty {
                    continuation.resume()
                    return
                }
                restoreWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelRestoreWaiter(id: waiterID) }
        }
    }

    private func cancelRestoreWaiter(id waiterID: UUID) {
        restoreWaiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
    }

    func finishRestore(snapshot: EntitlementSnapshot) {
        guard !pendingRestores.isEmpty else { return }
        pendingRestores.removeFirst().resume(returning: snapshot)
    }

    func releaseAll() {
        isReleased = true
        for continuation in pendingRestores {
            continuation.resume(throwing: CancellationError())
        }
        pendingRestores.removeAll()
        for waiter in restoreWaiters.values {
            waiter.resume(throwing: CancellationError())
        }
        restoreWaiters.removeAll()
    }
}

private final class WriteCountingSecureKeyValueStore: SecureKeyValueStore {
    private let backing = InMemoryKeyValueStore()
    private let counts = Mutex<[String: Int]>([:])

    func writeCount(for keyName: String) -> Int {
        counts.withLock { $0[keyName, default: 0] }
    }

    func resetWriteCount() {
        counts.withLock { $0.removeAll() }
    }

    func lookup<Value>(_ key: KVKey<Value>) -> KeyValueLookupResult<Value> {
        backing.lookup(key)
    }

    @discardableResult
    func setValue<Value>(_ value: Value?, for key: KVKey<Value>) -> Bool {
        counts.withLock { $0[key.name, default: 0] += 1 }
        return backing.setValue(value, for: key)
    }

    @discardableResult
    func removeValue<Value>(for key: KVKey<Value>) -> Bool {
        backing.removeValue(for: key)
    }

    func contains<Value>(_ key: KVKey<Value>) -> Bool {
        backing.contains(key)
    }
}
