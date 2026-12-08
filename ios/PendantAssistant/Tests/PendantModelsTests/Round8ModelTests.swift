import Foundation
@testable import PendantModels
import Testing

// Reviews of PR #28 at 712fd00 and c61f5d4 in package code: a recording switch removes only the
// recording shown, never a session tail (Codex blocker 1), and a full marks file refuses the change
// whole; a superseded or accepted scan is handed back only while current (Codex G1); a cancelled scan
// is abandoned (Gemini). Synthetic data only.

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1, device: String = "dev") -> RecordingRange {
    RecordingRange.pages(device: device, session: session, epoch: "e1", first: first, last: last)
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

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var current = false
    var isSet: Bool { lock.withLock { current } }
    func set() { lock.withLock { current = true } }
}

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round8-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support), support)
}

private func isPrivate(_ page: UInt32, in library: AssistantLibrary) throws -> Bool {
    try library.loadPrivateMarks().recordingRanges.contains { $0.sameScope(pages(page, page)) && $0.contains(pages(page, page)) }
}

@Suite struct Round8ModelTests {
    // MARK: Codex blocker 1 (c61f5d4): turning a recording off removes exactly it, nothing else.

    /// The owner turns off pages 13 to 15, the last recording the list shows, while an older mark runs
    /// from page 14 to the end of the session. Whatever the list's scan: fresh, stale after an archive
    /// change, overtaken by a newer scan before the write, or with scans publishing during it, page 16
    /// stays Private and pages 13 to 15 are no longer.
    @Test func page16StaysPrivateWhateverTheListShowed() throws {
        enum Case: CaseIterable { case fresh, staleAfterAnArchiveChange, newerScanBeforeTheWrite, scansDuringTheWrite }
        for scenario in Case.allCases {
            let generation = Generation()
            let index = ArchivePageIndex(archiveGeneration: { generation.value })
            _ = index.finish(index.beginScan(), clock: clock([13, 14, 15]), unlockedThroughout: true)
            let (library, support) = temporaryLibrary()
            defer { try? FileManager.default.removeItem(at: support) }
            try library.setPrivate(true, range: tail(from: 14))
            let stop = StopFlag()
            var publisher: Thread?
            switch scenario {
            case .fresh: break
            case .staleAfterAnArchiveChange: generation.commit()
            case .newerScanBeforeTheWrite:
                generation.commit()
                _ = index.finish(index.beginScan(), clock: clock([13, 14, 15, 16]), unlockedThroughout: true)
            case .scansDuringTheWrite:
                let thread = Thread {
                    while !stop.isSet {
                        generation.commit()
                        _ = index.finish(index.beginScan(), clock: clock([13, 14, 15, 16]), unlockedThroughout: true)
                    }
                }
                thread.start()
                publisher = thread
            }
            try library.setPrivate(false, range: pages(13, 15))
            stop.set()
            _ = publisher
            #expect(try isPrivate(16, in: library), "\(scenario)")
            #expect(try isPrivate(100, in: library), "\(scenario)")
            #expect(try !isPrivate(13, in: library) && !isPrivate(15, in: library), "\(scenario)")
        }
    }

    /// Codex's repro: the marks file is at its size limit, and removing a recording from the middle of a
    /// mark would split it and grow the file. The change is refused with a message and nothing is
    /// written: after a reopen, page 100 is still Private, and so is the recording.
    @Test func aFullMarksFileRefusesTheChangeWhole() throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let limit = AssistantLibrary.sizeLimit(AssistantLibrary.privateMarksName)
        let mark = RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: 10, packet: 0),
                                  end: PagePosition(page: .max, packet: PagePosition.endOfPage))
        func filled(_ count: Int, pad: Int) -> PrivateMarkSet {
            var ranges: Set<RecordingRange> = [mark]
            for i in 0..<count {
                let device = i == 0 ? "f" + String(repeating: "x", count: pad) : "f"
                ranges.insert(pages(1, 1, session: UInt32(1000 + i), device: device))
            }
            return PrivateMarkSet(recordingRanges: Array(ranges))
        }
        func size(_ marks: PrivateMarkSet) throws -> Int { try AssistantLibrary.encodeMarks(marks).count }
        func split(_ marks: PrivateMarkSet) -> PrivateMarkSet {
            var copy = marks
            copy.unmark(pages(13, 15))
            return copy
        }
        let each = (try size(filled(100, pad: 0)) - size(filled(0, pad: 0))) / 100
        var count = (limit - (try size(filled(0, pad: 0)))) / each
        var full = filled(count, pad: 0)
        while try size(full) > limit {
            count -= 1
            full = filled(count, pad: 0)
        }
        let growth = try size(split(full)) - size(full)
        full = filled(full.recordingRanges.count - 1, pad: max(0, min(79, limit - (try size(full)) - growth + 1)))
        try #require(try size(full) <= limit && size(split(full)) > limit)
        let bytes = try AssistantLibrary.encodeMarks(full)
        try library.setPrivate(true, range: pages(1, 1, session: 9))
        try bytes.write(to: library.directory.appending(path: AssistantLibrary.privateMarksName))

        #expect(throws: AssistantLibraryError(AssistantLibrary.marksFullMessage)) {
            try library.setPrivate(false, range: pages(13, 15))
        }
        let reopened = AssistantLibrary(support: support)
        #expect(try Data(contentsOf: reopened.directory.appending(path: AssistantLibrary.privateMarksName)) == bytes)
        #expect(try isPrivate(100, in: reopened) && isPrivate(13, in: reopened))
    }

    // MARK: Codex G1 (c61f5d4): the archive's counter is read inside the index's locked decision.

    /// A scripted interleaving: the archive changes right after the scan is published, before
    /// `finish` hands its snapshot back. The snapshot is not handed back as current.
    @Test func anAcceptedScanStaleOnReturnLeavesTheIndexNotCurrent() {
        final class Script: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [UInt64]
            init(_ values: [UInt64]) { self.values = values }
            func next() -> UInt64 { lock.withLock { values.count > 1 ? values.removeFirst() : values[0] } }
        }
        // Read at the scan's start, at publication, then as it is handed back.
        let script = Script([0, 0, 1])
        let index = ArchivePageIndex(archiveGeneration: { script.next() })
        #expect(index.finish(index.beginScan(), clock: clock([1]), unlockedThroughout: true) == .accepted)
        #expect(index.current == nil)
    }

    /// The counter is read while the index's lock is held: a call into the index from another thread,
    /// made at the moment the counter is read during publication, waits until the decision is made.
    @Test func theArchiveCounterIsReadUnderTheIndexLock() {
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            var index: ArchivePageIndex?
            let returned = StopFlag()
            let done = DispatchSemaphore(value: 0)
            var sawWait = false
            func read() -> UInt64 {
                let call = lock.withLock { () -> Int in calls += 1; return calls }
                // The second read is publication's.
                if call == 2, let index {
                    Thread.detachNewThread { [self] in
                        _ = index.generation
                        returned.set()
                        done.signal()
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                    sawWait = !returned.isSet
                }
                return 0
            }
        }
        let probe = Probe()
        let index = ArchivePageIndex(archiveGeneration: { probe.read() })
        probe.index = index
        #expect(index.finish(index.beginScan(), clock: clock([1]), unlockedThroughout: true) == .accepted)
        probe.done.wait()
        #expect(probe.sawWait)
    }

    // MARK: Codex G1: an older scan finishing after a newer one is superseded, never accepted.

    @Test func anOlderScanAfterANewerOneIsSuperseded() throws {
        let generation = Generation()
        let index = ArchivePageIndex(archiveGeneration: { generation.value })
        let older = index.beginScan()
        let newer = index.beginScan()
        #expect(index.finish(newer, clock: clock([1]), unlockedThroughout: true) == .accepted)
        #expect(index.finish(older, clock: clock([1]), unlockedThroughout: true) == .superseded)
        let first = index.beginScan()
        let second = index.beginScan()
        _ = index.finish(second, clock: clock([1]), unlockedThroughout: true)
        generation.commit()
        #expect(index.finish(first, clock: clock([1]), unlockedThroughout: true) == .superseded)

        // Three scans: the second is accepted, the third fails, then the first finishes.
        let three = ArchivePageIndex()
        let a = three.beginScan()
        let b = three.beginScan()
        let c = three.beginScan()
        _ = three.finish(b, clock: clock([1]), unlockedThroughout: true)
        #expect(three.finish(c, clock: nil, unlockedThroughout: true) == .rejected)
        for unlocked in [true, false] {
            #expect(three.finish(a, clock: clock([1]), unlockedThroughout: unlocked) == .superseded)
        }
    }

    // MARK: Gemini: a cancelled scan is abandoned, not failed.

    @Test func aCancelledNewerScanLeavesAnOlderOneAccepted() {
        let index = ArchivePageIndex()
        let older = index.beginScan()
        _ = index.beginScan() // cancelled: never finished
        #expect(index.finish(older, clock: clock([1]), unlockedThroughout: true) == .accepted)
        #expect(index.current != nil)

        // A newer scan that really failed still overtakes it.
        let failing = ArchivePageIndex()
        let first = failing.beginScan()
        let second = failing.beginScan()
        _ = failing.finish(second, clock: nil, unlockedThroughout: true)
        #expect(failing.finish(first, clock: clock([1]), unlockedThroughout: true) == .superseded)
        #expect(failing.current == nil)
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
