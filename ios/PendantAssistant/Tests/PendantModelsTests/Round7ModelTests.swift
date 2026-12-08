import Foundation
import PendantModels
import Testing

// Round 7 review findings on PR #28 in package code (Codex blocker 1, Gemini G1). Synthetic data only.

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

private let morning = Date(timeIntervalSince1970: 1_796_083_200)

private func clock(_ numbers: [UInt32]) -> ArchivePageClock {
    ArchivePageClock(pages: numbers.map {
        ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0,
                              span: DateInterval(start: morning.addingTimeInterval(Double($0) * 60), duration: 60))
    })
}

/// A stand-in for the archive's own change counter.
private final class Generation: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    var value: UInt64 { lock.withLock { count } }
    func commit() { lock.withLock { count += 1 } }
}

@Suite struct Round7ModelTests {
    // MARK: Gemini G1: overlapping scans never reject each other.

    /// Two unlocked scans that overlap, finishing in either order: neither is a failure, and the index is
    /// current. The outcome only says whether a scan was published to the privacy index; every caller
    /// goes on with its own snapshot (review of 808ec7d, Codex finding 1).
    @Test func overlappingScansFinishInEitherOrderWithoutAFailure() {
        for newerFirst in [true, false] {
            let index = ArchivePageIndex()
            let first = index.beginScan()
            let second = index.beginScan()
            if newerFirst {
                #expect(index.finish(second, clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
                #expect(index.finish(first, clock: clock([1, 2]), unlockedThroughout: true) == .superseded)
            } else {
                #expect(index.finish(first, clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
                #expect(index.finish(second, clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
            }
            #expect(index.current != nil)
        }
    }

    /// The archive changing while a scan runs supersedes it quietly, and the index waits for the scan the
    /// change schedules. A locked scan is rejected.
    @Test func anArchiveChangeSupersedesAndALockRejects() {
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let during = index.beginScan()
        generation.commit()
        #expect(index.finish(during, clock: clock([1]), unlockedThroughout: true) == .superseded)
        #expect(index.current == nil)
        let after = index.beginScan()
        #expect(index.finish(after, clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
        let locked = index.beginScan()
        #expect(index.finish(locked, clock: clock([1, 2]), unlockedThroughout: false) == .rejected)
        #expect(index.current == nil)
        // A failed scan reports nothing for an older scan still running: that one is superseded.
        let older = index.beginScan()
        let failing = index.beginScan()
        #expect(index.finish(failing, clock: nil, unlockedThroughout: true) == .rejected)
        #expect(index.finish(older, clock: nil, unlockedThroughout: true) == .superseded)
    }

    /// Publishing the same clock again moves no epoch; a different one does.
    @Test func republishingTheSameClockMovesNoEpoch() {
        let epoch = PrivacyEpoch()
        let index = ArchivePageIndex(epoch: epoch)
        #expect(index.finish(index.beginScan(), clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
        let settled = epoch.value
        #expect(index.finish(index.beginScan(), clock: clock([1, 2]), unlockedThroughout: true) == .accepted)
        #expect(epoch.value == settled)
        #expect(index.finish(index.beginScan(), clock: clock([1, 2, 3]), unlockedThroughout: true) == .accepted)
        #expect(epoch.value != settled)
    }
}
