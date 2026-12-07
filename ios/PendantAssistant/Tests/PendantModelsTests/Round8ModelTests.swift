import Foundation
@testable import PendantModels
import Testing

// Review of PR #28 at 712fd00 in package code: Codex blocker 1 (a newer scan between the last check
// and the marks write), Codex G1 (a superseded scan handed a snapshot that is no longer current), and
// Gemini's cancelled scan. Synthetic data only.

private func pages(_ first: UInt32, _ last: UInt32) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: first, last: last)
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

/// A stand-in for the archive's own change counter.
private final class Generation: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    var value: UInt64 { lock.withLock { count } }
    func commit() { lock.withLock { count += 1 } }
}

private final class Published: @unchecked Sendable {
    private let lock = NSLock()
    private var current = false
    var value: Bool { lock.withLock { current } }
    func set() { lock.withLock { current = true } }
}

/// The owner turns off pages 13 to 15, listed by `listing` as the session's last recording, while a
/// mark runs from page 14 to the end of the session. Returns whether the tail was cleared and whether
/// page 16 is still Private.
private func turnOff(listing: ArchivePageIndex.Scan, index: ArchivePageIndex,
                     hooks: AssistantLibrary.MarksHooks) throws -> (ended: Bool, page16Private: Bool) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round8-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    var library = AssistantLibrary(support: support)
    try library.setPrivate(true, range: tail(from: 14))
    library.hooks = hooks
    let ended = try library.setPrivate(false, range: pages(13, 15), endingSessionListedBy: listing, archive: index)
    let marks = try library.loadPrivateMarks().recordingRanges
    return (ended, marks.contains { $0.firstPage <= 16 && $0.lastPage >= 16 })
}

@Suite struct Round8ModelTests {
    private func listed() throws -> (Generation, ArchivePageIndex, AcceptedScans<String>, ArchivePageIndex.Scan) {
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let scans = AcceptedScans<String>(index: index)
        let scan = scans.begin()
        _ = scans.finish(scan, snapshot: "13-15", clock: clock([13, 14, 15]), unlockedThroughout: true)
        return (generation, index, scans, try #require(scans.listing?.scan))
    }

    // MARK: Codex blocker 1: the last check and the write are atomic with respect to publication.

    /// Codex's repro: page 16 commits and a newer scan publishes after the switch was checked but
    /// before the file is replaced. Page 16 stays Private.
    @Test func aNewerScanBeforeTheWriteKeepsPage16Private() throws {
        let (generation, index, scans, listing) = try listed()
        var hooks = AssistantLibrary.MarksHooks()
        hooks.beforeHoldingPublication = {
            generation.commit()
            let newer = scans.begin()
            _ = scans.finish(newer, snapshot: "13-16", clock: clock([13, 14, 15, 16]), unlockedThroughout: true)
        }
        let result = try turnOff(listing: listing, index: index, hooks: hooks)
        #expect(!result.ended && result.page16Private)
    }

    /// The archive's own counter cannot be held: a page committed while the file is replaced puts the
    /// tail back before publication resumes.
    @Test func anArchiveChangeDuringTheWritePutsTheTailBack() throws {
        let (generation, index, _, listing) = try listed()
        var hooks = AssistantLibrary.MarksHooks()
        hooks.afterEndingSession = { generation.commit() }
        let result = try turnOff(listing: listing, index: index, hooks: hooks)
        #expect(!result.ended && result.page16Private)
    }

    /// While the file is replaced no scan can begin, publish or fail; one that tries waits until the
    /// write and its last check are done.
    @Test func publicationWaitsForTheWrite() throws {
        let (_, index, _, listing) = try listed()
        let published = Published()
        let done = DispatchSemaphore(value: 0)
        var hooks = AssistantLibrary.MarksHooks()
        hooks.afterEndingSession = {
            Thread.detachNewThread {
                let newer = index.beginScan()
                _ = index.publish(clock([13, 14, 15, 16]), from: newer)
                published.set()
                done.signal()
            }
            Thread.sleep(forTimeInterval: 0.1)
            #expect(!published.value)
        }
        let result = try turnOff(listing: listing, index: index, hooks: hooks)
        #expect(result.ended && !result.page16Private)
        done.wait()
        #expect(published.value)
    }

    /// With nothing in between, a fresh list clears the tail.
    @Test func aFreshListStillClearsTheTail() throws {
        let (_, index, _, listing) = try listed()
        let result = try turnOff(listing: listing, index: index, hooks: AssistantLibrary.MarksHooks())
        #expect(result.ended && !result.page16Private)
    }

    // MARK: Codex G1: a superseded scan is handed a newer snapshot only while it is current.

    @Test func aSupersededScanGetsOnlyACurrentSnapshot() throws {
        // An archive change after the newer scan was accepted.
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let scans = AcceptedScans<String>(index: index)
        let older = scans.begin()
        let newer = scans.begin()
        #expect(scans.finish(newer, snapshot: "newer", clock: clock([1]), unlockedThroughout: true).snapshot == "newer")
        #expect(scans.finish(older, snapshot: "older", clock: clock([1]), unlockedThroughout: true).snapshot == "newer")
        let first = scans.begin()
        let second = scans.begin()
        _ = scans.finish(second, snapshot: "second", clock: clock([1]), unlockedThroughout: true)
        generation.commit()
        let late = scans.finish(first, snapshot: "first", clock: clock([1]), unlockedThroughout: true)
        #expect(!late.isFailure && late.snapshot == nil)

        // Three scans: the second is accepted, the third fails, then the first finishes.
        let three = AcceptedScans<String>(index: ArchivePageIndex())
        let a = three.begin()
        let b = three.begin()
        let c = three.begin()
        _ = three.finish(b, snapshot: "b", clock: clock([1]), unlockedThroughout: true)
        #expect(three.finish(c, snapshot: nil, clock: nil, unlockedThroughout: true).isFailure)
        for unlocked in [true, false] {
            let result = three.finish(a, snapshot: "a", clock: clock([1]), unlockedThroughout: unlocked)
            #expect(!result.isFailure && result.snapshot == nil)
        }
    }

    // MARK: Gemini: a cancelled scan is abandoned, not failed.

    @Test func aCancelledNewerScanLeavesAnOlderOneAccepted() {
        let scans = AcceptedScans<String>(index: ArchivePageIndex())
        let older = scans.begin()
        let newer = scans.begin()
        scans.abandon(newer)
        #expect(scans.finish(older, snapshot: "older", clock: clock([1]), unlockedThroughout: true).snapshot == "older")
        #expect(scans.index.current != nil)

        // A newer scan that really failed still overtakes it.
        let failing = AcceptedScans<String>(index: ArchivePageIndex())
        let first = failing.begin()
        let second = failing.begin()
        _ = failing.finish(second, snapshot: nil, clock: nil, unlockedThroughout: true)
        #expect(failing.finish(first, snapshot: "first", clock: clock([1]), unlockedThroughout: true).snapshot == nil)
        #expect(failing.index.current == nil)
    }

    // MARK: Codex: AI notes and marks are written only inside Assistant Library.

    /// Each file is written to a temporary file beside it in `Assistant Library`, then renamed over it,
    /// so nothing is written elsewhere in the support folder (whose backup scope differs) and no
    /// temporary file is left behind.
    @Test func notesAndMarksAreWrittenOnlyInsideAssistantLibrary() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "round8-notes-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let note = try AINoteRules.make(text: "Synthetic note.", title: nil, source: "ChatGPT", day: "2026-12-01", now: now).note
        try library.addAINote(note)
        try library.setPrivate(true, range: pages(1, 2))
        try library.deleteAINote(id: note.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: support.path) == [AssistantLibrary.folderName])
        let files = try FileManager.default.contentsOfDirectory(atPath: library.directory.path).sorted()
        #expect(files == [AssistantLibrary.aiNotesName, AssistantLibrary.privateMarksName].sorted())
    }
}
