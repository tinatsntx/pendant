import Foundation
import PendantModels
import Testing

/// Private marks when the same audio is saved under two or three Bluetooth IDs and only one copy is shown.
@Suite struct SameAudioTests {
    private func pages(_ device: String, _ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
        .pages(device: device, session: session, epoch: "e1", first: first, last: last)
    }

    /// Pages 1 to 6 were saved under `old`, and again under `new` (all) and `third` (3 to 6).
    private var same: SameAudio {
        SameAudio([.init(shown: pages("old", 1, 6), hiddenDevice: "new"), .init(shown: pages("old", 3, 6), hiddenDevice: "third")])
    }

    private func source(_ range: RecordingRange, endKnown: Bool = true) -> TranscriptSource {
        TranscriptSource(range: range, endKnown: endKnown, span: nil)
    }

    private func marks(_ same: SameAudio, _ sources: [String: TranscriptSource],
                       shown: [(String, ClosedRange<UInt32>)]) throws -> (AssistantLibrary, StoredPrivacyMarks) {
        let support = FileManager.default.temporaryDirectory.appending(path: "same-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = AssistantLibrary(support: support)
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        let clock = ArchivePageClock(pages: shown.flatMap { device, pages in
            pages.map { ArchivePageClock.Page(device: device, session: 1, epoch: "e1", page: $0,
                                              span: DateInterval(start: start.addingTimeInterval(Double($0) * 60), duration: 60)) }
        }, sameAudio: same)
        // As Keeper makes it: an ID without a current page date is Private.
        let index = ArchivePageIndex(requiresTrustedDates: true)
        index.publish(clock, from: index.beginScan())
        return (library, StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(sources), archive: index))
    }

    @Test func aMarkOnEitherCopyProtectsBoth() async throws {
        let shown = "old:1:e1:1:0", later = "old:1:e1:7:0", hidden = "new:1:e1:1:0", hiddenToo = "third:1:e1:3:0"
        let sources = [shown: source(pages("old", 1, 6)), later: source(pages("old", 7, 9)),
                       hidden: source(pages("new", 1, 6)), hiddenToo: source(pages("third", 3, 6))]
        for marked in [pages("old", 2, 2), pages("new", 2, 2), pages("third", 5, 5), pages("new", 5, 5).throughEndOfSession] {
            let (library, marks) = try marks(same, sources, shown: [("old", 1...9)])
            defer { try? FileManager.default.removeItem(at: library.support) }
            // Text already saved from a hidden copy is Private with no mark at all: its pages have no date in the scan.
            #expect(await marks.privateRecordings(among: Set(sources.keys)) == [hidden, hiddenToo])
            try library.setPrivate(true, range: marked)
            #expect(await marks.privateRecordings(among: Set(sources.keys)) == [shown, hidden, hiddenToo], "\(marked)")
            #expect(await marks.privateRecordings(among: [shown], snapshots: sources) == [shown])
            let items = sources.keys.map { SourcedItem(sources: [$0], value: $0) }
            #expect(await SourceCheck.filter(items, marks: marks).allowedSources == [later])
        }
    }

    /// The control: without the scan's list of identical pages, a mark on the hidden copy misses the shown one.
    @Test func withoutTheSamePagesAMarkOnTheHiddenCopyWouldMissTheShownOne() async throws {
        let shown = "old:1:e1:1:0"
        let (library, marks) = try marks(SameAudio(), [shown: source(pages("old", 1, 6))], shown: [("old", 1...6)])
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.setPrivate(true, range: pages("new", 2, 2))
        #expect(await marks.privateRecordings(among: [shown]).isEmpty)
    }

    /// Partial overlap: only the audio both IDs hold carries a mark over, and by packet.
    @Test func aMarkCarriesOverOnlyForTheSharedAudio() async throws {
        let partial = SameAudio([.init(shown: pages("old", 4, 6), hiddenDevice: "new")])
        let first = "old:1:e1:1:0", second = "old:1:e1:4:0", split = "old:1:e1:5:20", tail = "new:1:e1:7:0"
        let sources = [first: source(pages("old", 1, 3)),
                       second: source(RecordingRange(device: "old", session: 1, epoch: "e1", start: PagePosition(page: 4, packet: 0),
                                                     end: PagePosition(page: 5, packet: 20))),
                       split: source(RecordingRange(device: "old", session: 1, epoch: "e1", start: PagePosition(page: 5, packet: 20),
                                                    end: PagePosition(page: 6, packet: PagePosition.endOfPage))),
                       tail: source(pages("new", 7, 9))]
        for (marked, expected) in [(pages("new", 7, 9), [tail]), (pages("new", 6, 9), [split, tail]), (pages("new", 4, 4), [second]),
                                   (pages("old", 1, 3), [first]), (pages("old", 6, 6), [split]), (pages("new", 1, 3), []),
                                   (RecordingRange(device: "new", session: 1, epoch: "e1", start: PagePosition(page: 5, packet: 0),
                                                   end: PagePosition(page: 5, packet: 20)), [second]),
                                   (pages("new", 4, 6, session: 2), [])] {
            let (library, marks) = try marks(partial, sources, shown: [("old", 1...6), ("new", 7...9)])
            defer { try? FileManager.default.removeItem(at: library.support) }
            try library.setPrivate(true, range: marked)
            #expect(await marks.privateRecordings(among: Set(sources.keys)) == Set(expected), "\(marked)")
        }
    }

    @Test func aTranscriptWithNoKnownEndIsPrivateThroughACopyMarkedLater() async throws {
        let id = "old:1:e1:1:0"
        let marks = PrivateMarkSet(recordingRanges: [pages("new", 6, 6)])
        let clock = ArchivePageClock(pages: [], sameAudio: same)
        #expect(StoredPrivacyMarks.privateRecordings(among: [id], marks: marks, sources: [:], clock: clock) == [id])
    }

    /// Turning a switch off removes only its own recording's audio, as without copies, so a mark on another copy keeps
    /// it on: that errs on the private side.
    @Test func theSwitchShowsAMarkOnAnyCopyAndOnlyRemovesItsOwn() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "same-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = AssistantLibrary(support: support)
        defer { try? FileManager.default.removeItem(at: support) }
        let switches = PrivateSwitches(), shown = pages("old", 1, 6)
        for device in ["old", "new", "third"] { try library.setPrivate(true, range: pages(device, 3, 6)) }
        for (removed, on) in [("old", true), ("new", true), ("third", false)] {
            try library.setPrivate(false, range: pages(removed, 1, 6))
            #expect(switches.isOn(.recording(shown), marks: try library.loadPrivateMarks(), same: same) == on)
            #expect(!switches.isOn(.recording(shown), marks: try library.loadPrivateMarks()), "with no scan, only its own marks show")
        }
    }

    /// The same page number with different bytes isn't the same audio: a mark on one never reaches the other.
    @Test func aDifferentPageUnderTheSameNumberKeepsItsOwnMark() async throws {
        let split = SameAudio([.init(shown: pages("old", 1, 2), hiddenDevice: "new"), .init(shown: pages("old", 4, 6), hiddenDevice: "new")])
        let old = "old:1:e1:3:0", new = "new:1:e1:3:0"
        let (library, marks) = try marks(split, [old: source(pages("old", 3, 3)), new: source(pages("new", 3, 3))],
                                         shown: [("old", 1...6), ("new", 3...3)])
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.setPrivate(true, range: pages("new", 3, 3))
        #expect(await marks.privateRecordings(among: [old, new]) == [new])
        #expect(!PrivateSwitches().isOn(.recording(pages("old", 3, 3)), marks: try library.loadPrivateMarks(), same: split))
        try library.setPrivate(true, range: pages("old", 3, 3))
        try library.setPrivate(false, range: pages("old", 3, 3))
        #expect(await marks.privateRecordings(among: [old, new]) == [new])
    }

    /// The switch reads the latest scan even while the archive has moved on; an outbound check refuses everything then.
    @Test func theSwitchUsesTheLatestScanAndOutboundChecksTheCurrentOne() async throws {
        let id = "old:1:e1:1:0"
        let (library, marks) = try marks(same, [id: source(pages("old", 1, 6))], shown: [("old", 1...6)])
        defer { try? FileManager.default.removeItem(at: library.support) }
        #expect(await marks.privateRecordings(among: [id]).isEmpty)
        #expect(marks.archive.sameAudio == same)
        marks.archive.archiveDidChange()
        #expect(marks.archive.sameAudio == same)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        marks.archive.scanFailed(marks.archive.beginScan())
        #expect(marks.archive.sameAudio.isEmpty)
    }

    @Test func copiesAreFoundFromAnyID() {
        #expect(Set(same.copies(of: pages("old", 2, 4))) == [pages("new", 2, 4), pages("third", 3, 4)])
        #expect(Set(same.copies(of: pages("new", 2, 4))) == [pages("old", 2, 4), pages("third", 3, 4)])
        #expect(Set(same.copies(of: pages("third", 3, 9))) == [pages("old", 3, 6), pages("new", 3, 6)])
        #expect(same.copies(of: pages("old", 7, 9)).isEmpty)
        #expect(same.copies(of: pages("old", 1, 6, session: 2)).isEmpty)
        #expect(SameAudio().copies(of: pages("old", 1, 6)).isEmpty)
    }
}
