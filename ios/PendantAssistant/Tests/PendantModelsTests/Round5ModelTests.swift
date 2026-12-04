import Foundation
import PendantModels
import Testing

// Round 5 review findings on PR #28 (Codex 2-7, Gemini 2 and 3), in package code. Synthetic data only.

private let london = TimeZone(identifier: "Europe/London")!
private let reykjavik = TimeZone(identifier: "Atlantic/Reykjavik")!

private func listed(_ day: String, _ zone: TimeZone) -> DateInterval {
    PrivateDayMark.interval(of: day, in: zone)!
}

private func at(_ page: UInt32, _ packet: UInt32 = 0) -> PagePosition {
    PagePosition(page: page, packet: packet)
}

private func run(_ start: PagePosition, _ end: PagePosition, session: UInt32 = 1) -> RecordingRange {
    RecordingRange(device: "dev", session: session, epoch: "e1", start: start, end: end)
}

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

private func page(_ number: UInt32, minute: Double) -> ArchivePageClock.Page {
    ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: number,
                          span: DateInterval(start: Date(timeIntervalSince1970: 1_796_083_200 + minute * 60), duration: 60))
}

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round5-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support), support)
}

/// A counter a test moves, standing in for the archive's own generation.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    var value: UInt64 { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

// MARK: Codex's invariant tests, as given.

@Test func reviewExactDayOwnership() throws {
    let name = "2026-10-25"
    let london = try #require(PrivateDayMark.interval(of: name, in: TimeZone(identifier: "Europe/London")!))
    let iceland = try #require(PrivateDayMark.interval(of: name, in: TimeZone(identifier: "Atlantic/Reykjavik")!))
    let longMark = PrivateDayMark(day: name, timeZone: "Europe/London", shown: london)
    let shortMark = PrivateDayMark(day: name, timeZone: "Atlantic/Reykjavik", shown: iceland)
    var marks = PrivateMarkSet(dayMarks: [longMark, shortMark])
    marks.unmarkDay(name, covering: iceland)
    #expect(marks.dayMarks.contains(longMark))
}

@Test func reviewFailedRangeMessageSurvivesPartialUnmark() {
    let whole = RecordingRange.pages(device: "synthetic", session: 1, epoch: "e", first: 10, last: 20)
    let left = RecordingRange.pages(device: "synthetic", session: 1, epoch: "e", first: 10, last: 15)
    let right = RecordingRange.pages(device: "synthetic", session: 1, epoch: "e", first: 16, last: 20)
    var switches = PrivateSwitches()
    let on = switches.request(true, .recording(whole))
    switches.written(on, true, .recording(whole), failure: "Synthetic write failure")
    let off = switches.request(false, .recording(right))
    switches.written(off, false, .recording(right), failure: nil)
    #expect(switches.problem(.recording(left)) != nil)
}

@Test func reviewPageClockNeedsContinuousEvidence() {
    func page(_ n: UInt32) -> ArchivePageClock.Page {
        .init(device: "synthetic", session: 1, epoch: "e", page: n,
              span: DateInterval(start: Date(timeIntervalSince1970: 1000 + Double(n)), duration: 1))
    }
    let clock = ArchivePageClock(pages: [page(10), page(12)])
    let range = RecordingRange.pages(device: "synthetic", session: 1, epoch: "e", first: 10, last: 12)
    #expect(clock.span(of: range) == nil)
}

@Test func reviewWholeDayRequiresMoreThanOneSecond() throws {
    let interval = try #require(PrivateDayMark.interval(of: "2026-12-01", in: .gmt))
    let oneSecond = DateInterval(start: interval.start, duration: 1)
    let damaged = PrivateDayMark(day: "2026-12-01", timeZone: "UTC", shown: oneSecond)
    #expect(!PrivateMarkSet(dayMarks: [damaged]).isValid)
}

@Suite struct Round5ModelTests {
    // MARK: Codex 2: day marks and holds are removed by exact identity.

    /// Reykjavík's Oct 25 2026 (24 h) lies inside London's (25 h, the clocks go back); both end at the
    /// same instant. Turning either listing off removes only its own mark, saved or held.
    @Test func unmarkingOneListingNeverRemovesAnotherZonesMark() throws {
        let name = "2026-10-25"
        let long = listed(name, london)
        let short = listed(name, reykjavik)
        #expect(long.duration == 25 * 3600 && short.duration == 24 * 3600 && long.end == short.end)
        let londonMark = PrivateDayMark(day: name, timeZone: "Europe/London", shown: long)
        let icelandMark = PrivateDayMark(day: name, timeZone: "Atlantic/Reykjavik", shown: short)

        var shorterOff = PrivateMarkSet(dayMarks: [londonMark, icelandMark])
        shorterOff.unmarkDay(name, shown: short, timeZone: "Atlantic/Reykjavik")
        #expect(shorterOff.dayMarks == [londonMark])
        var longerOff = PrivateMarkSet(dayMarks: [londonMark, icelandMark])
        longerOff.unmarkDay(name, shown: long, timeZone: "Europe/London")
        #expect(longerOff.dayMarks == [icelandMark])

        // Each listing owns only its own mark, though London's covers Reykjavík's hours.
        let onlyLondon = PrivateMarkSet(dayMarks: [londonMark])
        #expect(onlyLondon.covers(day: name, shown: short))
        #expect(!onlyLondon.owns(day: name, shown: short, timeZone: "Atlantic/Reykjavik"))
        #expect(onlyLondon.owns(day: name, shown: long, timeZone: "Europe/London"))
        let switches = PrivateSwitches()
        #expect(!switches.isOn(.day(name, shown: short, timeZone: "Atlantic/Reykjavik"), marks: onlyLondon))
        #expect(switches.isOn(.day(name, shown: long, timeZone: "Europe/London"), marks: onlyLondon))

        // Holds, both directions.
        for (off, offZone, kept) in [(short, "Atlantic/Reykjavik", londonMark), (long, "Europe/London", icelandMark)] {
            let pending = PendingPrivateMarks()
            pending.hold(PrivateMarkSet(dayMarks: [londonMark]), key: "d:london")
            pending.hold(PrivateMarkSet(dayMarks: [icelandMark]), key: "d:iceland")
            pending.releaseDay(name, shown: off, timeZone: offZone)
            #expect(pending.snapshot.dayMarks == [kept])
        }
    }

    /// The same through Assistant Library, both directions.
    @Test func theLibraryUnmarksByIdentity() throws {
        let name = "2026-10-25"
        for (offZone, keptZone) in [("Atlantic/Reykjavik", "Europe/London"), ("Europe/London", "Atlantic/Reykjavik")] {
            let (library, support) = temporaryLibrary()
            defer { try? FileManager.default.removeItem(at: support) }
            try library.setPrivate(true, day: name, timeZone: london)
            try library.setPrivate(true, day: name, timeZone: reykjavik)
            try library.setPrivate(false, day: name, timeZone: TimeZone(identifier: offZone)!)
            let left = try library.loadPrivateMarks().dayMarks
            #expect(left.count == 1)
            #expect(left.compactMap(\.timeZone) == [keptZone])
        }
    }

    // MARK: Codex 6: a stored interval must be exactly the listed day in its zone.

    @Test func aDayMarkMustHoldTheWholeListedDay() throws {
        // 23, 24 and 25 hour days in London: each valid with its exact interval.
        for (name, hours) in [("2026-03-29", 23.0), ("2026-06-01", 24.0), ("2026-10-25", 25.0)] {
            let whole = listed(name, london)
            #expect(whole.duration == hours * 3600)
            let mark = PrivateDayMark(day: name, timeZone: "Europe/London", shown: whole)
            #expect(mark.shown == whole)
            #expect(PrivateMarkSet(dayMarks: [mark]).isValid)
            // Anything else is refused: a 24-hour stretch on a 25-hour day, an hour late, one second.
            for wrong in [DateInterval(start: whole.start, duration: 24 * 3600),
                          DateInterval(start: whole.start.addingTimeInterval(3600), end: whole.end.addingTimeInterval(3600)),
                          DateInterval(start: whole.start, duration: 1)] where wrong != whole {
                let damaged = PrivateDayMark(day: name, timeZone: "Europe/London", shown: wrong)
                #expect(damaged.shown == nil)
                #expect(!PrivateMarkSet(dayMarks: [damaged]).isValid)
            }
        }
        // A zone this iPhone does not know: a plausible whole day is kept and covers every zone.
        let unknownDay = PrivateDayMark(day: "2026-12-01", timeZone: "Mars/Olympus_Mons",
                                        shown: DateInterval(start: listed("2026-12-01", .gmt).start, duration: 24 * 3600))
        #expect(PrivateMarkSet(dayMarks: [unknownDay]).isValid)
        #expect(unknownDay.covered == PrivateDayMark.everyZone("2026-12-01"))
        let unknownSecond = PrivateDayMark(day: "2026-12-01", timeZone: "Mars/Olympus_Mons",
                                           shown: DateInterval(start: listed("2026-12-01", .gmt).start, duration: 1))
        #expect(!PrivateMarkSet(dayMarks: [unknownSecond]).isValid)
    }

    /// A marks file holding a one-second day is refused: the file is kept as it is, nothing is
    /// exported, and the reason is given.
    @Test func aDamagedDayMarkFailsClosed() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let file = library.directory.appending(path: "private-marks.json")
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        let bytes = Data(#"{"schema": 4, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817776001}], "recordings": []}"#.utf8)
        try bytes.write(to: file)
        #expect(throws: (any Error).self) { try library.loadPrivateMarks() }
        #expect(throws: (any Error).self) { try library.setPrivate(true, range: pages(1, 2)) }
        #expect(try Data(contentsOf: file) == bytes)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        #expect(await marks.privateRecordings(among: ["dev:1:e1:0:0"]) == ["dev:1:e1:0:0"])
    }

    // MARK: Codex 4: a span needs every page.

    @Test func aPageClockNeedsEveryPageOfTheRange() async throws {
        let full = ArchivePageClock(pages: (10...12).map { page($0, minute: Double($0)) })
        #expect(full.span(of: pages(10, 12)) == DateInterval(start: page(10, minute: 10).span.start, end: page(12, minute: 12).span.end))
        let gap = ArchivePageClock(pages: [page(10, minute: 10), page(12, minute: 12)])
        #expect(gap.span(of: pages(10, 12)) == nil)
        #expect(gap.span(of: pages(10, 10)) != nil)
        // A page listed twice, as when a recording is split mid-page, counts once.
        let split = ArchivePageClock(pages: [page(10, minute: 10), page(11, minute: 11), page(11, minute: 11.5), page(12, minute: 12)])
        #expect(split.span(of: pages(10, 12)) != nil)
        // Unknown coverage makes only that transcript Private, only while a day is marked.
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let index = ArchivePageIndex()
        index.publish(ArchivePageClock(pages: [page(10, minute: 10), page(12, minute: 12), page(20, minute: 20)]), from: index.beginScan())
        let sources = FixedTranscriptSources([
            "dev:1:e1:10:0": TranscriptSource(range: pages(10, 12), endKnown: true, span: nil),
            "dev:1:e1:20:0": TranscriptSource(range: pages(20, 20), endKnown: true, span: nil),
        ])
        let marks = StoredPrivacyMarks(library: library, transcripts: sources, archive: index)
        #expect(await marks.privateRecordings(among: ["dev:1:e1:10:0", "dev:1:e1:20:0"]).isEmpty)
        try library.setPrivate(true, day: "2027-01-05", timeZone: .gmt)
        #expect(await marks.privateRecordings(among: ["dev:1:e1:10:0", "dev:1:e1:20:0"]) == ["dev:1:e1:10:0"])
    }

    // MARK: Codex 5: contradictory provenance counts as unknown.

    @Test func contradictoryProvenanceCountsAsUnknown() {
        let id = "dev:1:e1:10:0"
        func audio(session: UInt32 = 1, firstPage: UInt32 = 10, firstPacket: UInt32 = 0, lastPage: UInt32 = 15,
                   device: String = "dev", epoch: String = "e1") -> TranscriptSource.SavedAudio {
            .init(device: device, session: session, epoch: epoch, firstPage: firstPage, firstPacket: firstPacket,
                  lastPage: lastPage, endPacket: nil)
        }
        func check(_ audio: TranscriptSource.SavedAudio?, _ revision: String?) -> TranscriptSource? {
            TranscriptSource.checked(recordingID: id, audio: audio, revision: revision, span: nil, version: "v")
        }
        let consistent = check(audio(), "10:15:6")
        #expect(consistent?.endKnown == true)
        #expect(consistent?.range == pages(10, 15))
        #expect(consistent?.version == "v")
        #expect(check(nil, "10:15:6")?.range == pages(10, 15))
        #expect(check(nil, "10:15:6")?.endKnown == true)
        #expect(check(audio(), nil)?.endKnown == true)
        // Each contradiction: unknown end, never the narrower claim.
        for contradictory in [check(audio(session: 2), "10:15:6"), check(audio(device: "other"), nil), check(audio(epoch: "e2"), nil),
                              check(audio(firstPage: 11), nil), check(audio(firstPacket: 5), nil),
                              check(audio(lastPage: 9), nil), check(audio(lastPage: 14), "10:15:6"),
                              check(nil, "10:15:3"), check(nil, "9:15:7"), check(nil, "10:15:06"), check(nil, "10:9:0"),
                              check(nil, "10:15"), check(nil, "ten:15:6"), check(nil, nil)] {
            #expect(contradictory?.endKnown == false)
            #expect(contradictory?.range == RecordingRange(recordingID: id))
        }
        #expect(TranscriptSource.checked(recordingID: "rec-A", audio: nil, revision: nil, span: nil, version: nil) == nil)
        // Unknown counts as reaching the end of the session: a mark after it makes it Private.
        var marks = PrivateMarkSet()
        marks.mark(pages(40, 41))
        let unknown = check(audio(session: 2), "10:15:6")!
        #expect(StoredPrivacyMarks.privateRecordings(among: [id], marks: marks, sources: [id: unknown], clock: nil) == [id])
        #expect(StoredPrivacyMarks.privateRecordings(among: [id], marks: marks, sources: [id: consistent!], clock: nil).isEmpty)
    }

    // MARK: Codex 7: a partial turn-off keeps the message on the rest.

    @Test func aSavedWriteSettlesOnlyTheAudioItCovers() {
        var switches = PrivateSwitches()
        let on = switches.request(true, .recording(pages(10, 20)))
        switches.written(on, true, .recording(pages(10, 20)), failure: "The disk is full.")
        let off = switches.request(false, .recording(pages(16, 20)))
        switches.written(off, false, .recording(pages(16, 20)), failure: nil)
        #expect(switches.problem(.recording(pages(10, 15))) != nil)
        #expect(switches.problem(.recording(pages(16, 20))) == nil)
        #expect(switches.problem(.recording(pages(12, 18))) != nil)
        // A saved mark over part of the rest settles that part too.
        let mark = switches.request(true, .recording(pages(10, 12)))
        switches.written(mark, true, .recording(pages(10, 12)), failure: nil)
        #expect(switches.problem(.recording(pages(10, 12))) == nil)
        #expect(switches.problem(.recording(pages(13, 15))) != nil)
        let rest = switches.request(false, .recording(pages(13, 15)))
        switches.written(rest, false, .recording(pages(13, 15)), failure: nil)
        #expect(switches.problem(.recording(pages(10, 20))) == nil)
    }

    // MARK: Codex 3: the archive index goes stale when the archive commits, not when consumers hear.

    @Test func theArchiveIndexGoesStaleTheMomentTheArchiveChanges() {
        let archive = Counter()
        let index = ArchivePageIndex(archiveGeneration: { archive.value })
        index.publish(ArchivePageClock(pages: [page(1, minute: 1)]), from: index.beginScan())
        #expect(index.current != nil)
        let composed = index.generation
        archive.bump()
        #expect(index.current == nil)
        #expect(index.generation != composed)
        // A scan that starts after the change publishes a current clock.
        index.publish(ArchivePageClock(pages: [page(1, minute: 1)]), from: index.beginScan())
        #expect(index.current != nil)
        // One that started before it does not.
        let early = index.beginScan()
        archive.bump()
        index.publish(ArchivePageClock(pages: [page(1, minute: 1)]), from: early)
        #expect(index.current == nil)
    }

    // MARK: Gemini 2: recordings owning the rest of their last page leave no ghost marks.

    @Test func recordingsRegroupedOnAPageBoundaryLeaveNothingBehind() throws {
        func recording(_ first: UInt32, _ firstPacket: UInt32, _ last: UInt32, _ endPacket: UInt32, owns: Bool) -> RecordingRange {
            RecordingRange.recording(device: "dev", session: 1, epoch: "e1", firstPage: first, firstPacket: firstPacket,
                                     lastPage: last, endPacket: endPacket, ownsRestOfLastPage: owns)!
        }
        // Real packet counts: page 15 holds 100 packets, page 20 holds 80.
        let ab = recording(10, 0, 20, 80, owns: true)
        let a = recording(10, 0, 15, 100, owns: true)
        let b = recording(16, 0, 20, 80, owns: true)
        #expect(ab == pages(10, 20) && a == pages(10, 15) && b == pages(16, 20))
        var marks = PrivateMarkSet()
        marks.mark(ab)
        marks.unmark(a)
        marks.unmark(b)
        #expect(marks.recordingRanges.isEmpty)
        // With the packet count as the end, a sliver of page 15 would stay marked with no switch for it.
        var ghost = PrivateMarkSet()
        ghost.mark(ab)
        ghost.unmark(run(at(10), at(15, 100)))
        ghost.unmark(run(at(16), at(20, 80)))
        #expect(!ghost.recordingRanges.isEmpty)
        // An older schema 3 mark through page 15 clears too.
        var schema3 = PrivateMarkSet()
        schema3.mark(RecordingRange(recordingID: "dev:1:e1:10:0", end: PagePosition(page: 15, packet: PagePosition.endOfPage))!)
        schema3.unmark(a)
        #expect(schema3.recordingRanges.isEmpty)
        // Split mid-page at the length limit: the first ends where the second starts, exactly.
        let first = recording(10, 0, 15, 37, owns: false)
        let second = recording(15, 37, 20, 80, owns: true)
        var split = PrivateMarkSet()
        split.mark(ab)
        split.unmark(first)
        #expect(split.recordingRanges == [second])
        split.unmark(second)
        #expect(split.recordingRanges.isEmpty)
    }

    /// An older mark running to the end of its session (saved without its last page) goes when the owner
    /// turns off, as the last recording listed in its session, the recording it starts in. Round 6
    /// (Codex blocker 2) narrowed this: a tail that starts before or after that recording stays.
    @Test func turningOffASessionsLastRecordingClearsItsOwnOpenTail() throws {
        let tail = try #require(RecordingRange(recordingID: "dev:1:e1:10:0")).throughEndOfSession
        #expect(tail.reachesEndOfSession)
        let r1 = pages(10, 12), r2 = pages(13, 15)
        var notLast = PrivateMarkSet(recordingRanges: [tail])
        notLast.unmark(r2)
        #expect(notLast.recordingRanges.contains { $0.reachesEndOfSession })
        // The tail starts in r1, not r2: turning off r2 removes r2's audio only.
        var last = PrivateMarkSet(recordingRanges: [tail, pages(5, 6, session: 2).throughEndOfSession])
        last.unmark(r2, endingSession: true)
        #expect(last.recordingRanges == [r1, run(at(16), at(.max, PagePosition.endOfPage)), pages(5, 6, session: 2).throughEndOfSession])
        // Turning off r1 as the last listed recording removes the tail it started, whole.
        var own = PrivateMarkSet(recordingRanges: [tail, pages(5, 6, session: 2).throughEndOfSession])
        own.unmark(r1, endingSession: true)
        #expect(own.recordingRanges == [pages(5, 6, session: 2).throughEndOfSession])
        // A tail that starts after the recording stays.
        var later = PrivateMarkSet(recordingRanges: [r1, run(at(20), at(.max, PagePosition.endOfPage))])
        later.unmark(r2, endingSession: true)
        #expect(later.recordingRanges == [r1, run(at(20), at(.max, PagePosition.endOfPage))])
        // Through Assistant Library.
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, range: tail)
        try library.setPrivate(false, range: r1, endingSession: true)
        #expect(try library.loadPrivateMarks().recordingRanges.isEmpty)
    }

    // MARK: Gemini 3: a cold-start Shortcut waits for the archive to open, then scans.

    @Test func thePrivacyIndexWaitsForTheArchiveToOpen() async {
        let opened = Counter()
        let index = ArchivePageIndex()
        let clock = ArchivePageClock(pages: [page(1, minute: 1)])
        // Opens, then a scan publishes.
        let refreshed = await PrivacyIndexRefresh.ensure(index: index, timeout: .seconds(600), open: { opened.bump() },
                                                         scan: { index.publish(clock, from: index.beginScan()) })
        #expect(refreshed == .refreshed)
        #expect(opened.value == 1)
        // Already current: nothing is opened.
        #expect(await PrivacyIndexRefresh.ensure(index: index, timeout: .seconds(600), open: { opened.bump() }, scan: {}) == .current)
        #expect(opened.value == 1)
        // Never opens: refused at the timeout.
        let stale = ArchivePageIndex()
        let timedOut = await PrivacyIndexRefresh.ensure(index: stale, timeout: .milliseconds(20),
                                                        open: { try await Task.sleep(for: .seconds(3600)) }, scan: {})
        #expect(timedOut == .timedOut)
        // Fails to open, or the scan fails (a locked iPhone): refused.
        struct Closed: Error {}
        #expect(await PrivacyIndexRefresh.ensure(index: stale, timeout: .seconds(600), open: { throw Closed() }, scan: {}) == .failed)
        #expect(await PrivacyIndexRefresh.ensure(index: stale, timeout: .seconds(600), open: {},
                                                 scan: { stale.scanFailed(stale.beginScan()) }) == .failed)
        #expect(stale.current == nil)
    }
}
