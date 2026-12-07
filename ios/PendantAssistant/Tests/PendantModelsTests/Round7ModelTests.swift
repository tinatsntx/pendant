import Foundation
import PendantModels
import Testing

// Round 7 review findings on PR #28 in package code (Codex blocker 1, Gemini G1). Synthetic data only.

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

private func tail(from page: UInt32) -> RecordingRange {
    RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: page, packet: 0),
                   end: PagePosition(page: .max, packet: PagePosition.endOfPage))
}

private let morning = Date(timeIntervalSince1970: 1_796_083_200)

private func clock(_ numbers: [UInt32]) -> ArchivePageClock {
    ArchivePageClock(pages: numbers.map {
        ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0,
                              span: DateInterval(start: morning.addingTimeInterval(Double($0) * 60), duration: 60))
    })
}

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round7-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support), support)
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

    // MARK: Codex blocker 1: a stale list never erases an older Private tail.

    /// The tail is cleared only while the scan the list came from is still the current accepted scan
    /// when the change is applied. A newer scan (which may list a later recording), an archive change,
    /// or no listing at all: only the recording's own audio is unmarked.
    @Test func aStaleListCannotEraseAnOlderTail() throws {
        let recording = pages(13, 15)
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let scans = AcceptedScans<String>(index: index)
        let listed = scans.begin()
        _ = scans.finish(listed, snapshot: "list", clock: clock([13, 14, 15]), unlockedThroughout: true)
        let listing = try #require(scans.listing?.scan)

        func unmark(after change: () -> Void, listing: ArchivePageIndex.Scan?) throws -> (Bool, [RecordingRange]) {
            let (library, support) = temporaryLibrary()
            defer { try? FileManager.default.removeItem(at: support) }
            try library.setPrivate(true, range: tail(from: 14))
            change()
            let ended = try library.setPrivate(false, range: recording, endingSessionListedBy: listing, archive: index)
            return (ended, Array(try library.loadPrivateMarks().recordingRanges))
        }
        // Fresh: the tail starting inside the recording goes.
        let (ended, left) = try unmark(after: {}, listing: listing)
        #expect(ended && left.isEmpty)
        /// Only the recording's own audio went: the tail after it stays marked.
        func keptTail(_ result: (Bool, [RecordingRange])) -> Bool {
            !result.0 && result.1.count == 1 && result.1[0].firstPage >= 15 && result.1[0].lastPage == .max
        }
        // No listing.
        #expect(keptTail(try unmark(after: {}, listing: nil)))
        // A page committed after the list was made: the list may miss a later recording.
        #expect(keptTail(try unmark(after: { generation.commit() }, listing: listing)))
        // A newer scan accepted since, even of the same archive.
        let newer = scans.begin()
        _ = scans.finish(newer, snapshot: "newer", clock: clock([13, 14, 15, 16]), unlockedThroughout: true)
        #expect(keptTail(try unmark(after: {}, listing: listing)))
    }
}
