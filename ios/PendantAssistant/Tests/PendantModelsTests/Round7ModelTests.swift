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

    /// Two unlocked scans that overlap, finishing in either order: each caller gets an accepted snapshot
    /// to show and feed transcription (its own, or the newer one), and neither is a failure to report.
    @Test func overlappingScansFinishInEitherOrderWithoutAFailure() {
        for newerFirst in [true, false] {
            let scans = AcceptedScans<String>(index: ArchivePageIndex())
            let first = scans.begin()
            let second = scans.begin()
            let results: [AcceptedScans<String>.Result]
            if newerFirst {
                let late = scans.finish(second, snapshot: "second", clock: clock([1, 2]), unlockedThroughout: true)
                let early = scans.finish(first, snapshot: "first", clock: clock([1, 2]), unlockedThroughout: true)
                results = [late, early]
                #expect(early.snapshot == "second", "a superseded scan hands over the newer accepted snapshot")
            } else {
                let early = scans.finish(first, snapshot: "first", clock: clock([1, 2]), unlockedThroughout: true)
                let late = scans.finish(second, snapshot: "second", clock: clock([1, 2]), unlockedThroughout: true)
                results = [early, late]
                #expect(early.snapshot == "first" && late.snapshot == "second")
            }
            #expect(results.allSatisfy { !$0.isFailure && $0.snapshot != nil })
            // The list shows the newest accepted scan, and the index is current.
            #expect(scans.listing?.snapshot == "second" && scans.listing?.scan == second)
            #expect(scans.index.current != nil)
        }
    }

    /// The archive changing while a scan runs supersedes it quietly: nothing is shown from it, nothing
    /// is reported, and the index waits for the scan the change schedules. A locked scan is rejected.
    @Test func anArchiveChangeSupersedesAndALockRejects() {
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let scans = AcceptedScans<String>(index: index)
        let during = scans.begin()
        generation.commit()
        let result = scans.finish(during, snapshot: "during", clock: clock([1]), unlockedThroughout: true)
        #expect(!result.isFailure && result.snapshot == nil)
        #expect(index.current == nil && scans.listing == nil)
        let after = scans.begin()
        #expect(scans.finish(after, snapshot: "after", clock: clock([1, 2]), unlockedThroughout: true).snapshot == "after")
        let locked = scans.begin()
        #expect(scans.finish(locked, snapshot: "locked", clock: clock([1, 2]), unlockedThroughout: false).isFailure)
        #expect(index.current == nil)
        // A failed scan reports nothing for an older scan still running: that one is superseded.
        let older = scans.begin()
        let failing = scans.begin()
        #expect(scans.finish(failing, snapshot: nil, clock: nil, unlockedThroughout: true).isFailure)
        #expect(!scans.finish(older, snapshot: nil, clock: nil, unlockedThroughout: true).isFailure)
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
