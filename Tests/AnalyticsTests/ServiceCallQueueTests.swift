import Testing

@testable import Analytics

/// Collects the tags of queued calls in the order their work runs.
private actor Ledger {
    private(set) var tags: [Int] = []
    func record(_ tag: Int) { tags.append(tag) }
}

@Suite("ServiceCallQueue")
struct ServiceCallQueueTests {
    private let ledger = Ledger()

    private func call(_ kind: ServiceCallKind, tag: Int) -> QueuedServiceCall {
        let ledger = self.ledger
        return QueuedServiceCall(kind: kind) { await ledger.record(tag) }
    }

    /// Runs every remaining call, so ``Ledger/tags`` shows the pop order.
    private func drain(_ queue: inout ServiceCallQueue) async -> [Int] {
        while let call = queue.popFirst() {
            await call.work()
        }
        return await ledger.tags
    }

    /// Fills the queue to the cap with tracks tagged `1...capacity`.
    private func fillTracks(_ queue: inout ServiceCallQueue) {
        for tag in 1...ServiceCallQueue.droppableCapacity {
            queue.append(call(.track, tag: tag))
        }
    }

    @Test("Calls come out in the order they went in")
    func fifo() async {
        var queue = ServiceCallQueue()
        queue.append(call(.track, tag: 1))
        queue.append(call(.identity, tag: 2))
        queue.append(call(.reset, tag: 3))
        #expect(queue.count == 3)
        #expect(await drain(&queue) == [1, 2, 3])
        #expect(queue.isEmpty)
        #expect(queue.popFirst() == nil)
    }

    @Test("A track past the cap evicts the oldest track, not an older identity call")
    func overflowDropsOldestTrack() async {
        var queue = ServiceCallQueue()
        queue.append(call(.identity, tag: 0))
        fillTracks(&queue)
        queue.append(call(.track, tag: -1))
        #expect(queue.count == ServiceCallQueue.droppableCapacity + 1)
        let order = await drain(&queue)
        #expect(order.prefix(2) == [0, 2])
        #expect(order.last == -1)
    }

    @Test("Identity and reset calls are appended past the cap without dropping anything")
    func identityCallsNeverDropped() async {
        var queue = ServiceCallQueue()
        fillTracks(&queue)
        queue.append(call(.identity, tag: -1))
        queue.append(call(.reset, tag: -2))
        #expect(queue.count == ServiceCallQueue.droppableCapacity + 2)
        let order = await drain(&queue)
        #expect(order.first == 1)
        #expect(order.suffix(2) == [-1, -2])
    }

    @Test("Popping and removing free room under the cap")
    func popAndRemoveMakeRoom() async {
        var queue = ServiceCallQueue()
        fillTracks(&queue)
        _ = queue.popFirst()
        queue.append(call(.track, tag: -1))
        #expect(queue.count == ServiceCallQueue.droppableCapacity)
        queue.removeAll { $0.kind.isDroppable }
        #expect(queue.isEmpty)
        fillTracks(&queue)
        #expect(queue.count == ServiceCallQueue.droppableCapacity)
        #expect(await drain(&queue).first == 1)
    }

    @Test("droppableCount tracks only droppable calls across appends, pops, overflows, and removals")
    func droppableCountAccuracy() {
        var queue = ServiceCallQueue()
        #expect(queue.droppableCount == 0)

        queue.append(call(.identity, tag: 1))
        queue.append(call(.reset, tag: 2))
        queue.append(call(.consentGrant, tag: 3))
        #expect(queue.count == 3)
        #expect(queue.droppableCount == 0)

        queue.append(call(.track, tag: 4))
        queue.append(call(.track, tag: 5))
        #expect(queue.count == 5)
        #expect(queue.droppableCount == 2)

        _ = queue.popFirst()  // identity
        _ = queue.popFirst()  // reset
        _ = queue.popFirst()  // consentGrant
        #expect(queue.droppableCount == 2)

        _ = queue.popFirst()  // track 4
        #expect(queue.droppableCount == 1)

        queue.removeAll { !$0.kind.survivesOptOut }
        #expect(queue.droppableCount == 0)
        #expect(queue.isEmpty)
    }

    @Test("Repeated overflows behind a leading non-droppable call preserve FIFO order and cap")
    func repeatedOverflowsBehindNonDroppableHead() async {
        var queue = ServiceCallQueue()
        queue.append(call(.identity, tag: 0))
        let totalTracks = ServiceCallQueue.droppableCapacity + 2_500
        for tag in 1...totalTracks {
            queue.append(call(.track, tag: tag))
        }

        #expect(queue.count == ServiceCallQueue.droppableCapacity + 1)
        #expect(queue.droppableCount == ServiceCallQueue.droppableCapacity)

        let drained = await drain(&queue)
        #expect(queue.isEmpty)
        #expect(queue.count == 0)
        #expect(queue.droppableCount == 0)
        #expect(drained.first == 0)
        let expectedTail = Array((totalTracks - ServiceCallQueue.droppableCapacity + 1)...totalTracks)
        #expect(Array(drained.dropFirst()) == expectedTail)
    }

    @Test("Draining many interleaved reset and consent calls preserves FIFO order and empties storage")
    func largeDrainPreservesOrder() async {
        var queue = ServiceCallQueue()
        let count = 2_000
        var expected: [Int] = []
        for tag in 1...count {
            queue.append(call(.reset, tag: tag))
            expected.append(tag)
            if tag < count {
                queue.append(call(.consentGrant, tag: -tag))
                expected.append(-tag)
            }
        }
        #expect(queue.count == expected.count)
        #expect(queue.droppableCount == 0)

        let drained = await drain(&queue)
        #expect(drained == expected)
        #expect(queue.isEmpty)
        #expect(queue.popFirst() == nil)
    }

    @Test(
        "Consecutive reset calls coalesce while keeping earliest barrier sequence and non-adjacent resets remain ordered"
    )
    func coalescesConsecutiveResetsPreservingSequence() async {
        var queue = ServiceCallQueue()
        let ledger = self.ledger
        queue.append(QueuedServiceCall(kind: .reset, sequence: 10) { await ledger.record(1) })
        queue.append(QueuedServiceCall(kind: .reset, sequence: 11) { await ledger.record(2) })
        #expect(queue.count == 1)
        #expect(queue.firstSequence == 10)

        queue.append(QueuedServiceCall(kind: .track, sequence: 12) { await ledger.record(3) })
        queue.append(QueuedServiceCall(kind: .reset, sequence: 13) { await ledger.record(4) })
        #expect(queue.count == 3)

        let drained = await drain(&queue)
        #expect(drained == [2, 3, 4])
        #expect(queue.firstSequence == nil)
    }

    @Test("firstSequence advances past tombstone slots in O(1) when popping head")
    func firstSequenceAdvancesPastTombstones() async {
        var queue = ServiceCallQueue()
        let ledger = self.ledger
        queue.append(QueuedServiceCall(kind: .identity, sequence: 1) { await ledger.record(0) })
        for tag in 1...(ServiceCallQueue.droppableCapacity + 1) {
            let seq = UInt64(tag + 1)
            queue.append(QueuedServiceCall(kind: .track, sequence: seq) { await ledger.record(tag) })
        }
        // Index 1 (`track` seq 2) was evicted to tombstone; index 0 is `identity` (seq 1).
        #expect(queue.firstSequence == 1)
        _ = queue.popFirst()
        // Advancing past tombstone reveals track(tag: 2) with sequence 3 in O(1).
        #expect(queue.firstSequence == 3)
    }

    @Test("Identity calls past identityCapacity evict the oldest identity call while keeping tracks and resets")
    func identityCapDropsOldestIdentityOnly() async {
        var queue = ServiceCallQueue()
        queue.append(call(.track, tag: -1))
        queue.append(call(.reset, tag: -2))
        let overflow = 5
        for tag in 1...(ServiceCallQueue.identityCapacity + overflow) {
            queue.append(call(.identity, tag: tag))
        }
        #expect(queue.identityCount == ServiceCallQueue.identityCapacity)
        #expect(queue.droppableCount == 1)

        let drained = await drain(&queue)
        let expectedIdentities = Array((overflow + 1)...(ServiceCallQueue.identityCapacity + overflow))
        #expect(drained == [-1, -2] + expectedIdentities)
        #expect(queue.identityCount == 0)
        #expect(queue.isEmpty)
    }
}
