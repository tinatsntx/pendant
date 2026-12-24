import Foundation
import PendantModels
import Testing

/// Private marks when the same audio is saved under two or three Bluetooth IDs.
@Suite struct SameAudioTests {
    private func pages(_ device: String, _ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
        .pages(device: device, session: session, epoch: "e1", first: first, last: last)
    }

    /// Pages 1 to 2 are held by `old` and `new`, and 3 to 6 by `third` too.
    private var same: SameAudio {
        SameAudio([.init(pages: pages("old", 1, 2), devices: ["new", "old"]),
                   .init(pages: pages("new", 3, 6), devices: ["new", "old", "third"])])
    }

    private func source(_ range: RecordingRange, endKnown: Bool = true) -> TranscriptSource {
        TranscriptSource(range: range, endKnown: endKnown, span: nil)
    }

    private func marks(_ same: SameAudio, _ sources: [String: TranscriptSource],
                       scanned: [(String, ClosedRange<UInt32>)]) throws -> (AssistantLibrary, StoredPrivacyMarks) {
        let support = FileManager.default.temporaryDirectory.appending(path: "same-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = AssistantLibrary(support: support)
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        let clock = ArchivePageClock(pages: scanned.flatMap { device, pages in
            pages.map { ArchivePageClock.Page(device: device, session: 1, epoch: "e1", page: $0,
                                              span: DateInterval(start: start.addingTimeInterval(Double($0) * 60), duration: 60)) }
        }, sameAudio: same)
        // As Keeper makes it: an ID without a current page date is Private.
        let index = ArchivePageIndex(requiresTrustedDates: true)
        index.publish(clock, from: index.beginScan())
        return (library, StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(sources), archive: index))
    }

    /// Every copy keeps its dates in the scan, so its words can be used as on an archive that isn't doubled.
    @Test func aMarkOnAnyCopyCountsForAll() async throws {
        let old = "old:1:e1:1:0", later = "old:1:e1:7:0", new = "new:1:e1:1:0", third = "third:1:e1:3:0"
        let sources = [old: source(pages("old", 1, 6)), later: source(pages("old", 7, 9)),
                       new: source(pages("new", 1, 6)), third: source(pages("third", 3, 6))]
        for marked in [pages("old", 4, 4), pages("new", 4, 4), pages("third", 5, 5), pages("new", 5, 5).throughEndOfSession] {
            let (library, marks) = try marks(same, sources, scanned: [("old", 1...9), ("new", 1...6), ("third", 3...6)])
            defer { try? FileManager.default.removeItem(at: library.support) }
            #expect(await marks.privateRecordings(among: Set(sources.keys)).isEmpty)
            try library.setPrivate(true, range: marked)
            #expect(await marks.privateRecordings(among: Set(sources.keys)) == [old, new, third], "\(marked)")
            #expect(await marks.privateRecordings(among: [old], snapshots: sources) == [old])
            let items = sources.keys.map { SourcedItem(sources: [$0], value: $0) }
            #expect(await SourceCheck.filter(items, marks: marks).allowedSources == [later])
        }
    }

    /// The control: without the scan's list of identical pages, a mark on one copy misses the other.
    @Test func withoutTheSamePagesAMarkWouldMissTheOtherCopy() async throws {
        let id = "old:1:e1:1:0"
        let (library, marks) = try marks(SameAudio(), [id: source(pages("old", 1, 6))], scanned: [("old", 1...6)])
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.setPrivate(true, range: pages("new", 2, 2))
        #expect(await marks.privateRecordings(among: [id]).isEmpty)
    }

    /// Partial overlap, as when both recordings stay listed: only the audio both IDs hold carries a mark over, by packet,
    /// and turning a mark off removes only the selected range.
    @Test func aMarkCarriesOverOnlyForTheSharedAudio() async throws {
        let partial = SameAudio([.init(pages: pages("old", 4, 6), devices: ["new", "old"])])
        let first = "old:1:e1:1:0", second = "old:1:e1:4:0", split = "old:1:e1:5:20", other = "new:1:e1:4:0", tail = "new:1:e1:7:0"
        let sources = [first: source(pages("old", 1, 3)),
                       second: source(RecordingRange(device: "old", session: 1, epoch: "e1", start: PagePosition(page: 4, packet: 0),
                                                     end: PagePosition(page: 5, packet: 20))),
                       split: source(RecordingRange(device: "old", session: 1, epoch: "e1", start: PagePosition(page: 5, packet: 20),
                                                    end: PagePosition(page: 6, packet: PagePosition.endOfPage))),
                       other: source(pages("new", 4, 6)), tail: source(pages("new", 7, 9))]
        for (marked, expected) in [(pages("new", 7, 9), [tail]), (pages("new", 6, 9), [split, other, tail]),
                                   (pages("new", 4, 4), [second, other]), (pages("old", 1, 3), [first]),
                                   (pages("old", 6, 6), [split, other]), (pages("new", 1, 3), []),
                                   (RecordingRange(device: "new", session: 1, epoch: "e1", start: PagePosition(page: 5, packet: 0),
                                                   end: PagePosition(page: 5, packet: 20)), [second, other]),
                                   (pages("new", 4, 6, session: 2), [])] {
            let (library, marks) = try marks(partial, sources, scanned: [("old", 1...6), ("new", 4...9)])
            defer { try? FileManager.default.removeItem(at: library.support) }
            try library.setPrivate(true, range: marked)
            #expect(await marks.privateRecordings(among: Set(sources.keys)) == Set(expected), "\(marked)")
        }
        let (library, marks) = try marks(partial, sources, scanned: [("old", 1...6), ("new", 4...9)])
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.setPrivate(true, range: pages("old", 1, 6))
        try library.setPrivate(true, range: pages("new", 4, 9))
        try library.setPrivate(false, range: pages("new", 4, 6))
        #expect(try library.loadPrivateMarks().recordingRanges == [pages("old", 1, 6), pages("new", 7, 9)])
        #expect(await marks.privateRecordings(among: [other]) == [other], "still marked through the other copy")
    }

    /// Three recordings where each pair shares different pages: a mark reaches exactly the holders of the marked page.
    @Test func aMarkFollowsEachPairOfThreeIDs() async throws {
        let chain = SameAudio([.init(pages: pages("a", 3, 3), devices: ["a", "b"]), .init(pages: pages("a", 4, 4), devices: ["a", "b", "c"]),
                               .init(pages: pages("b", 6, 7), devices: ["b", "c"]), .init(pages: pages("a", 9, 9), devices: ["a", "c"])])
        let a = "a:1:e1:1:0", b = "b:1:e1:3:0", c = "c:1:e1:4:0"
        let sources = [a: source(pages("a", 1, 9)), b: source(pages("b", 3, 7)), c: source(pages("c", 4, 9))]
        for (device, page, expected) in [("a", 1, [a]), ("a", 3, [a, b]), ("b", 3, [a, b]), ("a", 4, [a, b, c]), ("b", 4, [a, b, c]),
                                         ("c", 4, [a, b, c]), ("b", 6, [b, c]), ("c", 7, [b, c]), ("a", 9, [a, c]), ("c", 9, [a, c]),
                                         ("b", 5, [b])] as [(String, UInt32, Set<String>)] {
            let (library, marks) = try marks(chain, sources, scanned: [("a", 1...9), ("b", 3...7), ("c", 4...9)])
            defer { try? FileManager.default.removeItem(at: library.support) }
            try library.setPrivate(true, range: pages(device, page, page))
            #expect(await marks.privateRecordings(among: [a, b, c]) == expected, "\(device) \(page)")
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
        let switches = PrivateSwitches(), listed = pages("old", 1, 6)
        for device in ["old", "new", "third"] { try library.setPrivate(true, range: pages(device, 3, 6)) }
        for (removed, on) in [("old", true), ("new", true), ("third", false)] {
            try library.setPrivate(false, range: pages(removed, 1, 6))
            #expect(switches.isOn(.recording(listed), marks: try library.loadPrivateMarks(), same: same) == on)
            #expect(!switches.isOn(.recording(listed), marks: try library.loadPrivateMarks()), "with no scan, only its own marks show")
        }
    }

    /// The same page number with different bytes isn't the same audio: a mark on one never reaches the other.
    @Test func aDifferentPageUnderTheSameNumberKeepsItsOwnMark() async throws {
        let split = SameAudio([(1, 2), (4, 6)].map { .init(pages: pages("old", $0, $1), devices: ["new", "old"]) })
        let old = "old:1:e1:3:0", new = "new:1:e1:3:0"
        let (library, marks) = try marks(split, [old: source(pages("old", 3, 3)), new: source(pages("new", 3, 3))],
                                         scanned: [("old", 1...6), ("new", 1...6)])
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
        let (library, marks) = try marks(same, [id: source(pages("old", 1, 6))], scanned: [("old", 1...6)])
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
        // As the fewest ranges: neighbouring runs give neighbouring pieces.
        func copies(_ range: RecordingRange) -> Set<RecordingRange> { PrivateMarkSet(recordingRanges: same.copies(of: range)).recordingRanges }
        #expect(copies(pages("old", 2, 4)) == [pages("new", 2, 4), pages("third", 3, 4)])
        #expect(copies(pages("new", 2, 4)) == [pages("old", 2, 4), pages("third", 3, 4)])
        #expect(copies(pages("third", 3, 9)) == [pages("old", 3, 6), pages("new", 3, 6)])
        #expect(same.copies(of: pages("old", 7, 9)).isEmpty)
        #expect(same.copies(of: pages("old", 1, 6, session: 2)).isEmpty)
        #expect(SameAudio().copies(of: pages("old", 1, 6)).isEmpty)
    }
}
