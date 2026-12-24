import Foundation
import PendantModels
import Testing

private let chicago = TimeZone(identifier: "America/Chicago")!
private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
private let utc = TimeZone(identifier: "UTC")!

private func span(_ from: String, _ to: String) -> DateInterval {
    let iso = ISO8601DateFormatter()
    return DateInterval(start: iso.date(from: from)!, end: iso.date(from: to)!)
}

private func day(_ name: String, in zone: TimeZone) -> DateInterval {
    PrivateDayMark.interval(of: name, in: zone)!
}

private func at(_ page: UInt32, _ packet: UInt32 = 0) -> PagePosition {
    PagePosition(page: page, packet: packet)
}

/// Audio of device "dev", epoch "e1", from `start` up to `end`.
private func run(_ start: PagePosition, _ end: PagePosition, session: UInt32 = 1) -> RecordingRange {
    RecordingRange(device: "dev", session: session, epoch: "e1", start: start, end: end)
}

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

/// Six-minute pages of device "dev", epoch "e1": page `p` starts `p` times six minutes after `base`.
private func timeline(_ range: ClosedRange<UInt32>, base: String, session: UInt32 = 1) -> [ArchivePageClock.Page] {
    let start = ISO8601DateFormatter().date(from: base)!
    return range.map { page in
        ArchivePageClock.Page(device: "dev", session: session, epoch: "e1", page: page,
                              span: DateInterval(start: start.addingTimeInterval(Double(page) * 360), duration: 360))
    }
}

/// An archive index with one finished scan of these pages.
private func published(_ pages: [ArchivePageClock.Page]) -> ArchivePageIndex {
    let index = ArchivePageIndex()
    index.publish(ArchivePageClock(pages: pages), from: index.beginScan())
    return index
}

private func known(_ range: RecordingRange, span: DateInterval? = nil) -> TranscriptSource {
    TranscriptSource(range: range, endKnown: true, span: span)
}

/// Transcripts each made of the first page of its ID, and a current archive index in which that page
/// spans the given time.
private func oneScanWorld(_ items: [String: DateInterval]) -> (FixedTranscriptSources, ArchivePageIndex) {
    var sources: [String: TranscriptSource] = [:]
    var clock: [ArchivePageClock.Page] = []
    for (id, span) in items {
        let range = RecordingRange(recordingID: id)!
        sources[id] = known(range)
        clock.append(ArchivePageClock.Page(device: range.device, session: range.session, epoch: range.epoch,
                                           page: range.start.page, span: span))
    }
    return (FixedTranscriptSources(sources), published(clock))
}

/// Phase 2b: Private marks stored in Assistant Library and the shared source check (§4.3).
@Suite struct PrivateMarksTests {
    private func library() -> (AssistantLibrary, URL) {
        let support = FileManager.default.temporaryDirectory.appending(path: "marks-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (AssistantLibrary(support: support), support)
    }

    private func checking(_ library: AssistantLibrary, _ world: (FixedTranscriptSources, ArchivePageIndex),
                          pending: PendingPrivateMarks = PendingPrivateMarks()) -> StoredPrivacyMarks {
        StoredPrivacyMarks(library: library, transcripts: world.0, archive: world.1, pending: pending)
    }

    private func noSources(_ library: AssistantLibrary, pending: PendingPrivateMarks = PendingPrivateMarks()) -> StoredPrivacyMarks {
        StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex(), pending: pending)
    }

    @Test func unknownDatesStayPrivateWithoutMarksAtSourceAndTransport() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let index = ArchivePageIndex(requiresTrustedDates: true)
        let bad = ["dev:1:e1:1:0", "dev:1:e1:2:0", "dev:1:e1:3:0", "dev:1:e1:4:0"]
        let good = "dev:1:e1:6:0"
        let sources = [bad[0]: known(pages(1, 1)), bad[1]: known(pages(2, 2)), bad[2]: known(pages(3, 3)),
                       bad[3]: known(pages(4, 5)), good: known(pages(6, 6))]
        let marks = checking(library, (FixedTranscriptSources(sources), index))
        let ids = Set(sources.keys)
        #expect(await marks.privateRecordings(among: ids) == ids)
        // Epoch, future, missing and a legacy transcript spanning a clock jump.
        let clock = ArchivePageClock(pages: timeline(1...6, base: "2026-12-01T00:00:00Z"),
                                     unknownDates: [pages(1, 3), pages(5, 5)])
        index.publish(clock, from: index.beginScan())
        let items = ids.map { SourcedItem(sources: [$0], value: $0) }
        #expect(await SourceCheck.filter(items, marks: marks).allowedSources == [good])
        #expect(await SourceCheck.filter(items, marks: marks, snapshots: sources).allowedSources == [good])
        #expect(await SourceCheck.filter(items, marks: marks, snapshots: [:]).allowed.isEmpty)
        let gate = marks.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        let spec = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        for id in ids {
            let verdict = await gate.verdicts(provider: spec, url: url,
                                             purpose: .feature(.ask, background: false, sources: .recordings([id])))
            #expect(verdict.foreground == (id == good ? nil : OutboundRefusal.privateMaterial))
        }
        index.archiveDidChange()
        #expect(await marks.privateRecordings(among: ids) == ids)
    }

    @Test func aFreshPrivacyIndexKeepsTheLegacyDateAndProtectsVetoedAudio() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let dated = "dev:1:e1:1:0"
        let vetoed = "dev:1:e1:2:0"
        let missing = "dev:1:e1:3:0"
        let damaged = "dev:1:e1:4:0"
        let sources = FixedTranscriptSources([dated: known(pages(1, 1)), vetoed: known(pages(2, 2)),
                                              missing: known(pages(3, 3)), damaged: known(pages(4, 4))])
        let archive = ArchivePageIndex(requiresTrustedDates: true)
        let marks = checking(library, (sources, archive))
        let legacy = timeline(1...2, base: "2023-11-14T12:00:00Z")
        let clock = ArchivePageClock(pages: legacy, unreadable: [pages(3, 4)], unknownDates: [pages(2, 2)])
        archive.publish(clock, from: archive.beginScan())
        #expect(await marks.privateRecordings(among: [dated, vetoed, missing, damaged]) == [vetoed, missing, damaged])
        try library.setPrivate(true, day: "2023-11-14", shown: day("2023-11-14", in: utc), timeZone: "UTC")
        #expect(await marks.privateRecordings(among: [dated, vetoed]) == [dated, vetoed])
    }

    @Test func marksPersistAcrossInstances() throws {
        let (first, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(try first.loadPrivateMarks() == PrivateMarkSet())
        try first.setPrivate(true, day: "2026-12-01", shown: day("2026-12-01", in: chicago), timeZone: "America/Chicago")
        try first.setPrivate(true, recording: "rec-A:1:e1:0:0", lastPage: 4)
        let recA = RecordingRange.pages(device: "rec-A", session: 1, epoch: "e1", first: 0, last: 4)
        let second = AssistantLibrary(support: support)
        #expect(try second.loadPrivateMarks() == PrivateMarkSet(
            dayMarks: [PrivateDayMark(day: "2026-12-01", timeZone: "America/Chicago", shown: day("2026-12-01", in: chicago))],
            recordingRanges: [recA]))
        // Marking the same day as listed in another zone adds that interval; unmarking removes the day.
        try second.setPrivate(true, day: "2026-12-01", timeZone: losAngeles)
        #expect(try second.loadPrivateMarks().dayMarks.count == 2)
        try second.unmarkDay("2026-12-01")
        #expect(try first.loadPrivateMarks() == PrivateMarkSet(recordingRanges: [recA]))
        let text = try String(contentsOf: first.directory.appending(path: "private-marks.json"), encoding: .utf8)
        #expect(text.contains(#""schema" : 4"#))
    }

    @Test func aMarkChangeBumpsTheSettingsRevision() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let start = library.settingsRevision
        try library.setPrivate(true, recording: "rec-A:1:e1:0:0")
        let marked = library.settingsRevision
        #expect(marked > start)
        // Setting a mark that is already set changes nothing and leaves the revision.
        try library.setPrivate(true, recording: "rec-A:1:e1:0:0")
        #expect(library.settingsRevision == marked)
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        #expect(library.settingsRevision > marked)
    }

    /// The outbound gate documents that its revision covers the marks: a decision taken before a mark
    /// change is no longer current after it.
    @Test func aMarkChangeInvalidatesAGateDecision() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = noSources(library)
        let gate = marks.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        let spec = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        let verdicts = await gate.verdicts(provider: spec, url: url,
                                           purpose: .feature(.ask, background: false, sources: .recordings(["rec-A:1:e1:0:0"])))
        #expect(verdicts.foreground == nil)
        #expect(gate.isCurrent(verdicts))
        try library.setPrivate(true, recording: "rec-A:1:e1:0:0")
        #expect(!gate.isCurrent(verdicts))
        let reloaded = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        let after = await gate.verdicts(provider: reloaded, url: url,
                                        purpose: .feature(.ask, background: false, sources: .recordings(["rec-A:1:e1:0:0"])))
        #expect(after.foreground == .privateMaterial)
    }

    /// Gemini round 4, 5: a decision taken before a Private tap is not current once the tap holds its
    /// mark, though the settings revision has not moved yet: the gate also compares the holds counter.
    @Test func aHeldMarkMakesAnEarlierGateDecisionStale() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let marks = noSources(library, pending: pending)
        let gate = marks.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        let spec = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        let purpose = OutboundGate.Purpose.feature(.ask, background: false, sources: .recordings(["dev:1:e1:0:0"]))
        let before = await gate.verdicts(provider: spec, url: url, purpose: purpose)
        #expect(before.foreground == nil)
        #expect(gate.isCurrent(before))
        let revision = marks.settingsRevision()
        pending.hold(PrivateMarkSet(recordingRanges: [pages(0, 0)]), key: "r:held")
        #expect(marks.settingsRevision() == revision)
        #expect(!gate.isCurrent(before))
        let held = await gate.verdicts(provider: spec, url: url, purpose: purpose)
        #expect(held.foreground == .privateMaterial)
        #expect(gate.isCurrent(held))
        // Settling a hold the file now holds changes no protection, so it stales nothing.
        try library.setPrivate(true, range: pages(0, 0))
        let fresh = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        let saved = await gate.verdicts(provider: fresh, url: url, purpose: purpose)
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        #expect(gate.isCurrent(saved))
        // Turning it off releases at once, which stales the decision again.
        pending.hold(PrivateMarkSet(recordingRanges: [pages(4, 4)]), key: "r:other")
        let withOther = await gate.verdicts(provider: fresh, url: url, purpose: purpose)
        pending.release(key: "r:other")
        #expect(!gate.isCurrent(withOther))
    }

    /// Codex round 3, E (and Gemini 1): a Private toggle used to move the gate's revision by the pending
    /// marks' generation while model lists stayed stamped with the settings revision, so provider setup
    /// was refused with `policyChanged` until relaunch. The gate and the catalog share the settings
    /// revision; only hand-off text and the holds counter also move with marks still being written.
    @Test func aPrivateToggleLeavesTheGateAndModelListsInStep() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let marks = noSources(library, pending: pending)
        let gate = marks.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        let recA = try #require(RecordingRange(recordingID: "rec-A:1:e1:0:0"))
        // The owner turns a switch on: the mark is held, then written, then the file is read back.
        let handoffBefore = marks.handoffRevision()
        pending.hold(PrivateMarkSet(recordingRanges: [recA]), key: "r:rec-A")
        #expect(marks.handoffRevision() != handoffBefore)
        try library.setPrivate(true, recording: "rec-A:1:e1:0:0")
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        // The model list is read again, as provider setup does, and the gate accepts it.
        let spec = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        #expect(spec.catalogRevision == marks.settingsRevision())
        let setup = await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false))
        #expect(setup.foreground == nil)
        #expect(gate.isCurrent(setup))
        // A second toggle while the list is held stales it once; reading it again is current again.
        pending.hold(PrivateMarkSet(recordingRanges: [try #require(RecordingRange(recordingID: "rec-B:1:e1:0:0"))]), key: "r:rec-B")
        #expect(await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false)).foreground == nil)
        try library.setPrivate(true, recording: "rec-B:1:e1:0:0")
        #expect(await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false)).foreground == .policyChanged)
        let fresh = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        #expect(await gate.verdicts(provider: fresh, url: url, purpose: .setup(background: false)).foreground == nil)
        // A held mark already counts for the gate's privacy check.
        pending.hold(PrivateMarkSet(recordingRanges: [try #require(RecordingRange(recordingID: "rec-C:1:e1:0:0"))]), key: "r:rec-C")
        let held = await gate.verdicts(provider: fresh, url: url,
                                       purpose: .feature(.ask, background: false, sources: .recordings(["rec-C:1:e1:0:0"])))
        #expect(held.foreground == .privateMaterial)
    }

    @Test func aRecordingIsPrivateThroughItsDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        let world = oneScanWorld([
            "a:1:e1:0:0": span("2026-12-01T15:00:00Z", "2026-12-01T16:00:00Z"),
            "b:1:e1:0:0": span("2026-12-02T15:00:00Z", "2026-12-02T16:00:00Z"),
            // Starts the evening before and runs into Dec 1 in Chicago.
            "c:1:e1:0:0": span("2026-12-01T05:00:00Z", "2026-12-01T06:30:00Z"),
        ])
        let marks = checking(library, world)
        let all: Set<String> = ["a:1:e1:0:0", "b:1:e1:0:0", "c:1:e1:0:0", "unplaced:1:e1:0:0"]
        // "unplaced" has no saved source and no page in the index while a day is marked: Private.
        #expect(await marks.privateRecordings(among: all) == ["a:1:e1:0:0", "c:1:e1:0:0", "unplaced:1:e1:0:0"])
        try library.unmarkDay("2026-12-01")
        // With nothing marked, sources do not matter.
        #expect(await marks.privateRecordings(among: all).isEmpty)
    }

    /// Characterization, not a goal: what a mark covers when a new iPhone gives the same Pendant another Bluetooth ID,
    /// the same pages are saved again under it, and no scan has said they are the same. The second copy is not Private.
    /// With the scan's list of identical pages it is (`SameAudioTests`).
    @Test func characterizationARecordingMarkMissesTheSameAudioUnderANewBluetoothID() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = "old-phone-id:1:e1:0:0", new = "new-phone-id:1:e1:0:0"
        let hour = span("2026-12-01T15:00:00Z", "2026-12-01T16:00:00Z")
        let marks = checking(library, oneScanWorld([old: hour, new: hour]))
        try library.setPrivate(true, recording: old, lastPage: 0)
        #expect(await marks.privateRecordings(among: [old, new]) == [old])
        let items = [old, new].map { SourcedItem(sources: [$0], value: $0) }
        #expect(await SourceCheck.filter(items, marks: marks).allowedSources == [new])
        // A day mark goes by time, so it covers both copies.
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: [old, new]) == [old, new])
    }

    /// Review item 2: one passage from 23:59:55 to 00:00:10 makes its recording Private when the
    /// second day is marked, though it starts on the first.
    @Test func aPassageAcrossMidnightIsPrivateThroughEitherDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        // 23:59:55 to 00:00:10 in Chicago, Dec 1 to Dec 2.
        let marks = checking(library, oneScanWorld(["night:1:e1:0:0": span("2026-12-02T05:59:55Z", "2026-12-02T06:00:10Z")]))
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night:1:e1:0:0"]) == ["night:1:e1:0:0"])
        try library.unmarkDay("2026-12-02")
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night:1:e1:0:0"]) == ["night:1:e1:0:0"])
        try library.unmarkDay("2026-12-01")
        try library.setPrivate(true, day: "2026-12-03", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night:1:e1:0:0"]).isEmpty)
    }

    /// Second review G1: a recording that starts at 23:55 with six minutes of silence, first words at
    /// 00:01, is Private when the day it started on is marked: its pages start before midnight.
    @Test func silenceBeforeMidnightStillCountsForThatDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = checking(library, oneScanWorld(["quiet:1:e1:0:0": span("2026-12-02T05:55:00Z", "2026-12-02T06:01:10Z")]))
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["quiet:1:e1:0:0"]) == ["quiet:1:e1:0:0"])
    }

    /// A transcript's own times, joined with its pages' span, count too.
    @Test func aTranscriptsOwnTimesWidenItsPages() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: utc), timeZone: "UTC")
        let id = "dev:1:e1:0:0"
        let index = published(timeline(0...3, base: "2026-12-01T20:00:00Z"))
        let inside = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: known(pages(0, 3))]), archive: index)
        #expect(await inside.privateRecordings(among: [id]).isEmpty)
        let late = known(pages(0, 3), span: span("2026-12-01T20:00:00Z", "2026-12-02T00:10:00Z"))
        let widened = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: late]), archive: index)
        #expect(await widened.privateRecordings(among: [id]) == [id])
    }

    // MARK: Day marks store the interval the owner saw (Codex round 3, A)

    /// A day marked as listed in Chicago covers exactly the hours listed under it, wherever the iPhone
    /// is later. Nothing about the current zone or the store's zone enters the check.
    @Test func aDayMarkCoversTheIntervalItWasListedWith() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let items = [
            "chicago-night:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 00:15 Dec 2 Chicago
            "la-late:1:e1:0:0": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z"),       // 01:30 Dec 3 Chicago
            "later:1:e1:0:0": span("2026-12-03T12:00:00Z", "2026-12-03T12:10:00Z"),
        ]
        let marks = checking(library, oneScanWorld(items))
        #expect(await marks.privateRecordings(among: Set(items.keys)) == ["chicago-night:1:e1:0:0"])
        let stored = try library.loadPrivateMarks()
        #expect(stored.coveredIntervals == [day("2026-12-02", in: chicago)])
        // The switch shows the day Private only where the listed hours are covered.
        #expect(stored.covers(day: "2026-12-02", shown: day("2026-12-02", in: chicago)))
        #expect(!stored.covers(day: "2026-12-02", shown: day("2026-12-02", in: losAngeles)))
    }

    /// Codex round 3, A (first Gemini scenario): after travel to Los Angeles, Today lists Dec 1 in Los
    /// Angeles, and the owner marks it as listed. The mark stores that interval, so the passage at 22:15
    /// on Dec 1 in Los Angeles is covered, and the earlier hours of Dec 1 in Chicago are not added.
    @Test func markingADayAfterTravelStoresTheIntervalAsListed() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let listed = day("2026-12-01", in: losAngeles)
        try library.setPrivate(true, day: "2026-12-01", shown: listed, timeZone: "America/Los_Angeles")
        #expect(try library.loadPrivateMarks().dayMarks == [PrivateDayMark(day: "2026-12-01", timeZone: "America/Los_Angeles", shown: listed)])
        let items = [
            "dev:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 22:15 Dec 1 LA
            "dev:1:e1:1:0": span("2026-12-01T06:30:00Z", "2026-12-01T06:40:00Z"), // 00:30 Dec 1 Chicago, 22:30 Nov 30 LA
        ]
        let marks = checking(library, oneScanWorld(items))
        #expect(await marks.privateRecordings(among: Set(items.keys)) == ["dev:1:e1:0:0"])
    }

    /// Second Gemini scenario: a day marked in Chicago, then a trip to Los Angeles and back. The mark
    /// covers the Chicago day's hours throughout, the same before, during and after the trip.
    @Test func anExistingMarkIsTheSameBeforeDuringAndAfterTravel() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let items = [
            "dev:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 00:15 Dec 2 Chicago
            "dev:1:e1:1:0": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z"), // 01:30 Dec 3 Chicago
        ]
        let marks = checking(library, oneScanWorld(items))
        let all = Set(items.keys)
        let before = await marks.privateRecordings(among: all)
        #expect(before == ["dev:1:e1:0:0"])
        // Nothing the check reads depends on where the iPhone is; it gives the same answer every time.
        #expect(await marks.privateRecordings(among: all) == before)
        // Marking the date as listed in Los Angeles too adds those hours.
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: losAngeles), timeZone: "America/Los_Angeles")
        #expect(await marks.privateRecordings(among: all) == all)
        try library.unmarkDay("2026-12-02")
        #expect(await marks.privateRecordings(among: all).isEmpty)
    }

    /// Codex round 3, A: the check reads no time zone and nothing a screen shows. A regression guard on
    /// the source: the marks file may not read the current zone, and nothing finds a recording by an
    /// ID's first page any more (Gemini round 4, 3).
    @Test func thePrivacyCheckReadsNoTimeZone() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/PendantModels/PrivateMarks.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        for forbidden in ["TimeZone.current", ".autoupdatingCurrent", "NSTimeZone", "TimeZone.default", "timeZone: {",
                          "RecordingCoverageResolver", "unknownAudioAllowance", "holding(page", "firstPage =="] {
            #expect(!source.contains(forbidden), "PrivateMarks.swift reads \(forbidden)")
        }
    }

    /// Older marks: a schema 1 file has bare day names, which cover the date in every zone, from 14
    /// hours before its UTC start to 14 hours after its UTC end; a schema 2 day with a zone covers that
    /// zone's day. A later change writes schema 4 and keeps them as they were.
    @Test func olderMarksKeepTheirFailSafe() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "seed:1:e1:0:0")
        let file = library.directory.appending(path: "private-marks.json")
        try Data(#"{"schema": 1, "days": ["2026-12-02"], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"]))
        let items = [
            "chicago-night:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"),
            "kiritimati-start:1:e1:0:0": span("2026-12-01T10:00:00Z", "2026-12-01T10:05:00Z"), // Dec 2 00:00 at UTC+14
            "baker-end:1:e1:0:0": span("2026-12-03T11:55:00Z", "2026-12-03T11:59:00Z"),        // Dec 2 23:55 at UTC-12
            "before:1:e1:0:0": span("2026-12-01T09:00:00Z", "2026-12-01T09:59:00Z"),
            "after:1:e1:0:0": span("2026-12-03T14:01:00Z", "2026-12-03T14:30:00Z"),
        ]
        let marks = checking(library, oneScanWorld(items))
        #expect(await marks.privateRecordings(among: Set(items.keys))
            == ["chicago-night:1:e1:0:0", "kiritimati-start:1:e1:0:0", "baker-end:1:e1:0:0"])
        try library.setPrivate(true, recording: "r:1:e1:0:0")
        let rewritten = try String(contentsOf: file, encoding: .utf8)
        #expect(rewritten.contains(#""schema" : 4"#))
        let r = try #require(RecordingRange(recordingID: "r:1:e1:0:0"))
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"], recordingRanges: [r]))
        // Schema 2: a zone and no interval covers that zone's day; an unknown zone covers every zone.
        try Data(#"{"schema": 2, "days": [{"day": "2026-12-02", "timeZone": "America/Chicago"}], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().coveredIntervals == [day("2026-12-02", in: chicago)])
        try Data(#"{"schema": 2, "days": [{"day": "2026-12-02", "timeZone": "Mars/Olympus_Mons"}], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().coveredIntervals == [PrivateDayMark.everyZone("2026-12-02")!])
    }

    /// Codex round 4, 8: a schema 3 day mark with no zone always covers the date in every zone (±14 h
    /// around its UTC day). One that also stores an interval is refused, so it can never narrow.
    @Test func aZonelessSchema3MarkCoversEveryZone() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let file = library.directory.appending(path: "private-marks.json")
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        try Data(#"{"schema": 3, "days": [{"day": "2026-12-02"}], "recordings": []}"#.utf8).write(to: file)
        let read = try library.loadPrivateMarks()
        #expect(read.coveredIntervals == [PrivateDayMark.everyZone("2026-12-02")!])
        #expect(read.covers(day: "2026-12-02", shown: day("2026-12-02", in: chicago)))
        let marks = checking(library, oneScanWorld(["kiritimati-start:1:e1:0:0": span("2026-12-01T10:00:00Z", "2026-12-01T10:05:00Z")]))
        #expect(await marks.privateRecordings(among: ["kiritimati-start:1:e1:0:0"]) == ["kiritimati-start:1:e1:0:0"])
        let narrowed = #"{"schema": 3, "days": [{"day": "2026-12-01", "start": 817776000, "end": 817862400}], "recordings": []}"#
        try Data(narrowed.utf8).write(to: file)
        #expect(throws: (any Error).self) { try library.loadPrivateMarks() }
        #expect(await marks.privateRecordings(among: ["kiritimati-start:1:e1:0:0", "other:1:e1:0:0"]) == ["kiritimati-start:1:e1:0:0", "other:1:e1:0:0"])
    }

    /// Recording marks in older files: an ID alone (schemas 1 and 2) covers from its position through
    /// the end of its session; a schema 3 last page covers through the whole of that page.
    @Test func olderRecordingMarksConvertToRanges() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let file = library.directory.appending(path: "private-marks.json")
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        try Data(#"{"schema": 2, "days": [], "recordings": ["dev:1:e1:16:37"]}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().recordingRanges == [run(at(16, 37), at(.max, PagePosition.endOfPage))])
        try Data(#"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:16:37", "lastPage": 20}, {"id": "dev:2:e1:3:0"}]}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().recordingRanges == [run(at(16, 37), at(20, PagePosition.endOfPage)),
                                                                    run(at(3), at(.max, PagePosition.endOfPage), session: 2)])
    }

    /// Gemini G-a: on a day whose midnight a clock change skips, the day starts at 01:00, the first
    /// instant that exists, and still ends at the next midnight, not at 01:00 the day after.
    @Test(arguments: [("America/Santiago", "2026-09-06", "2026-09-06T04:00:00Z", "2026-09-07T03:00:00Z"),
                      ("America/Havana", "2026-03-08", "2026-03-08T05:00:00Z", "2026-03-09T04:00:00Z")])
    func aDayWhoseMidnightIsSkippedEndsAtTheNextMidnight(zoneID: String, day name: String, start: String, end: String) throws {
        let zone = try #require(TimeZone(identifier: zoneID))
        let interval = try #require(PrivateDayMark.interval(of: name, in: zone))
        #expect(interval == span(start, end))
        let next = try #require(PrivateDayMark.interval(of: name == "2026-09-06" ? "2026-09-07" : "2026-03-09", in: zone))
        #expect(next.start == interval.end)
    }

    // MARK: Each transcript is judged by its own audio (Codex round 4, F; Gemini round 4, 1)

    /// Cold-launch merge. Recording B (pages 16 to 20) is marked; Keeper closes; page 15 arrives, and on
    /// the next launch A is pages 10 to 20 and B's ID is gone. Nothing from the earlier run is in memory:
    /// a new library and a new check read only the marks file and each saved transcript's own audio.
    @Test func aMarkFollowsTheAudioAfterAColdLaunchMerge() async throws {
        let (first, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let a = "dev:1:e1:10:0", b = "dev:1:e1:16:0"
        try first.setPrivate(true, range: pages(16, 20))
        let library = AssistantLibrary(support: support)
        let saved = FixedTranscriptSources([a: known(pages(10, 14)), b: known(pages(16, 20))])
        let index = published(timeline(10...20, base: "2026-12-01T10:00:00Z"))
        let marks = StoredPrivacyMarks(library: library, transcripts: saved, archive: index)
        // B's old transcript is Private by its own audio; A's old transcript holds none of it.
        #expect(await marks.privateRecordings(among: [a, b]) == [b])
        // The merged recording's switch shows on: some of its audio is marked.
        #expect(try library.loadPrivateMarks().covers(range: pages(10, 20)))
        // A is transcribed again over the merged audio: now it holds B's audio too.
        let retranscribed = FixedTranscriptSources([a: known(pages(10, 20)), b: known(pages(16, 20))])
        #expect(await StoredPrivacyMarks(library: library, transcripts: retranscribed, archive: index)
            .privateRecordings(among: [a, b]) == [a, b])
        // A transcript saved without its end is Private once any mark in its session reaches its start.
        let unknownEnd = FixedTranscriptSources([:])
        let byID = StoredPrivacyMarks(library: library, transcripts: unknownEnd, archive: index)
        #expect(await byID.privateRecordings(among: ["dev:1:e1:12:0", "dev:1:e1:21:0", "dev:2:e1:12:0"]) == ["dev:1:e1:12:0"])
    }

    /// Codex round 4: an old transcript made before a split covers pages 10 to 20 under the first ID;
    /// after the split at P16:37 the second part grows past midnight. The old transcript is judged by
    /// its own audio: all before midnight, but it does hold part of the second recording.
    @Test func anOldTranscriptAcrossASplitFollowsItsOwnAudio() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let first = "dev:1:e1:10:0", second = "dev:1:e1:16:37"
        // Page 20 is 23:50 to 23:56 on Dec 1; page 21 runs into Dec 2.
        let base = "2026-12-01T21:50:00Z"
        let partOne = run(at(10), at(16, 37)), partTwo = run(at(16, 37), at(30, PagePosition.endOfPage))
        let old = known(pages(10, 20))
        let index = published(timeline(10...20, base: base))
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([first: old]), archive: index)
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: utc), timeZone: "UTC")
        #expect(await marks.privateRecordings(among: [first]).isEmpty)
        // The second part grows. Until a scan that starts after the change publishes, the check refuses.
        index.archiveDidChange()
        #expect(await marks.unavailable() == StoredPrivacyMarks.stillChecking)
        #expect(await marks.privateRecordings(among: [first]) == [first])
        index.publish(ArchivePageClock(pages: timeline(10...30, base: base)), from: index.beginScan())
        #expect(await marks.unavailable() == nil)
        let both = FixedTranscriptSources([first: old, second: known(partTwo)])
        let grown = StoredPrivacyMarks(library: library, transcripts: both, archive: index)
        #expect(await grown.privateRecordings(among: [first, second]) == [second])
        // The second recording's switch reaches the old transcript, but not one of the first part alone.
        try library.unmarkDay("2026-12-02")
        try library.setPrivate(true, range: partTwo)
        #expect(await grown.privateRecordings(among: [first, second]) == [first, second])
        let partOneOnly = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([first: known(partOne)]), archive: index)
        #expect(await partOneOnly.privateRecordings(among: [first]).isEmpty)
    }

    /// Gemini round 4, 1: a 1-hour split at P:37 leaves both recordings on page P. Marking one never
    /// marks the other, and unmarking one leaves the other's packets on page P marked, both ways.
    @Test func aMidPageSplitKeepsEachMarkToItsOwnPackets() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let one = run(at(10), at(16, 37)), two = run(at(16, 37), at(20, PagePosition.endOfPage))
        let ids = ["dev:1:e1:10:0": known(one), "dev:1:e1:16:37": known(two)]
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(ids), archive: ArchivePageIndex())
        try library.setPrivate(true, range: one)
        var stored = try library.loadPrivateMarks()
        #expect(stored.covers(range: one))
        #expect(!stored.covers(range: two))
        #expect(await marks.privateRecordings(among: Set(ids.keys)) == ["dev:1:e1:10:0"])
        try library.setPrivate(true, range: two)
        try library.setPrivate(false, range: two)
        stored = try library.loadPrivateMarks()
        #expect(stored.recordingRanges == [one])
        #expect(stored.covers(range: run(at(16), at(16, 37))))
        // The symmetric case.
        try library.setPrivate(false, range: one)
        try library.setPrivate(true, range: two)
        stored = try library.loadPrivateMarks()
        #expect(!stored.covers(range: one))
        #expect(await marks.privateRecordings(among: Set(ids.keys)) == ["dev:1:e1:16:37"])
        try library.setPrivate(true, range: one)
        try library.setPrivate(false, range: one)
        stored = try library.loadPrivateMarks()
        #expect(stored.recordingRanges == [two])
        #expect(stored.covers(range: run(at(16, 37), at(16, 38))))
        #expect(!stored.covers(range: run(at(16), at(16, 37))))
    }

    /// Gemini round 4, 1, legacy case: a mark or transcript without packet offsets covers its whole
    /// first and last page, so on a shared page it can only cover more.
    @Test func aRangeWithoutOffsetsCoversItsWholeLastPage() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let file = library.directory.appending(path: "private-marks.json")
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        let two = run(at(16, 37), at(20, PagePosition.endOfPage))
        try Data(#"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:10:0", "lastPage": 16}]}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().covers(range: two))
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(["dev:1:e1:16:37": known(two)]),
                                       archive: ArchivePageIndex())
        #expect(await marks.privateRecordings(among: ["dev:1:e1:16:37"]) == ["dev:1:e1:16:37"])
        // A transcript of the first part saved without its end packet holds the whole of page 16.
        try FileManager.default.removeItem(at: file)
        try library.setPrivate(true, range: two)
        let wholePage = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(["dev:1:e1:10:0": known(pages(10, 16))]),
                                           archive: ArchivePageIndex())
        #expect(await wholePage.privateRecordings(among: ["dev:1:e1:10:0"]) == ["dev:1:e1:10:0"])
    }

    /// Codex round 4, H: turning a recording's switch off subtracts only that recording's audio. A mark
    /// of 10 to 20 made before a split keeps 10 up to 16 when the second part (16 to 20) is unmarked.
    @Test func unmarkingOneRecordingLeavesTheRestOfAMark() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, range: pages(10, 20))
        try library.setPrivate(false, range: pages(16, 20))
        var stored = try library.loadPrivateMarks()
        #expect(stored.recordingRanges == [run(at(10), at(16))])
        #expect(stored.covers(range: pages(10, 15)))
        #expect(!stored.covers(range: pages(16, 20)))
        // The end of page 15 and the start of page 16 are one boundary: marks either side join into one,
        // and taking one away leaves nothing between them.
        #expect(stored.recordingRanges == [pages(10, 15)])
        var joined = PrivateMarkSet(recordingRanges: [pages(10, 15), pages(16, 20)])
        #expect(joined.recordingRanges == [pages(10, 20)])
        joined.unmark(pages(10, 15))
        #expect(joined.recordingRanges == [pages(16, 20)])
        #expect(joined.contains(PrivateMarkSet(recordingRanges: [run(at(16), at(20, PagePosition.endOfPage))])))
        // Another session's marks are untouched.
        try library.setPrivate(true, range: pages(16, 20, session: 2))
        try library.setPrivate(false, range: pages(10, 20))
        stored = try library.loadPrivateMarks()
        #expect(stored.recordingRanges == [pages(16, 20, session: 2)])
    }

    // MARK: The archive index (Codex round 4, G; Gemini round 4, 2)

    @Test func thePageClockRules() {
        let base = "2026-12-01T00:00:00Z"
        let start = ISO8601DateFormatter().date(from: base)!
        let clock = ArchivePageClock(pages: timeline(10...20, base: base) + timeline(5...5, base: base, session: 2))
        let twelveToFourteen = DateInterval(start: start.addingTimeInterval(12 * 360), end: start.addingTimeInterval(15 * 360))
        #expect(clock.span(of: pages(12, 14)) == twelveToFourteen)
        // A range that ends at packet 0 of a page holds none of that page; one that ends mid-page holds it.
        #expect(clock.span(of: run(at(12), at(15))) == twelveToFourteen)
        #expect(clock.span(of: run(at(12, 5), at(14, 3))) == twelveToFourteen)
        // The first or last page missing from this scan: no answer.
        #expect(clock.span(of: pages(18, 22)) == nil)
        #expect(clock.span(of: pages(8, 12)) == nil)
        // Another session never answers for this one.
        #expect(clock.span(of: pages(12, 14, session: 3)) == nil)
        #expect(clock.span(of: pages(5, 5, session: 2)) != nil)
    }

    /// Scans are numbered when they start. An older scan cannot publish last, a change makes the index
    /// not current at once, a scan that started before the change cannot make it current again, and a
    /// failed or cancelled scan leaves it not current.
    @Test func theArchiveIndexIsCurrentOnlyAfterAScanThatStartedAfterTheLastChange() {
        let index = ArchivePageIndex()
        #expect(index.current == nil)
        let older = ArchivePageClock(pages: timeline(0...0, base: "2026-12-01T00:00:00Z"))
        let newer = ArchivePageClock(pages: timeline(0...0, base: "2026-12-02T00:00:00Z"))
        let early = index.beginScan()
        let late = index.beginScan()
        #expect(index.publish(newer, from: late))
        #expect(!index.publish(older, from: early))
        #expect(index.current?.span(of: pages(0, 0)) == newer.span(of: pages(0, 0)))
        index.archiveDidChange()
        #expect(index.current == nil)
        // A scan that starts, then sees another change before it ends, is not published: its clock may
        // miss the change (Codex round 7). The index stays not current.
        let during = index.beginScan()
        index.archiveDidChange()
        #expect(!index.publish(newer, from: during))
        #expect(index.current == nil)
        let after = index.beginScan()
        #expect(index.publish(newer, from: after))
        #expect(index.current != nil)
        // A failed or cancelled scan drops the earlier clock, and no scan older than it may publish.
        let waiting = index.beginScan()
        let failed = index.beginScan()
        index.scanFailed(failed)
        #expect(index.current == nil)
        #expect(!index.publish(newer, from: waiting))
        #expect(index.current == nil)
        let next = index.beginScan()
        #expect(index.publish(newer, from: next))
        #expect(index.current != nil)
    }

    /// Codex round 4, G: after a sync writes pages, the index is stale until a new scan publishes. While
    /// any day is marked, saved or held, every transcript counts as Private and `unavailable` gives the
    /// refusal. Recording marks never depend on the index.
    @Test func aStaleIndexAfterASyncMeansRefusal() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let id = "dev:1:e1:0:0"
        let index = published(timeline(0...3, base: "2026-12-01T10:00:00Z"))
        let pending = PendingPrivateMarks()
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: known(pages(0, 3))]),
                                       archive: index, pending: pending)
        try library.setPrivate(true, range: pages(9, 9))
        index.archiveDidChange()
        #expect(await marks.unavailable() == nil)
        #expect(await marks.privateRecordings(among: [id]).isEmpty)
        index.publish(ArchivePageClock(pages: timeline(0...3, base: "2026-12-01T10:00:00Z")), from: index.beginScan())
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: utc), timeZone: "UTC")
        #expect(await marks.unavailable() == nil)
        #expect(await marks.privateRecordings(among: [id]).isEmpty)
        index.archiveDidChange()
        #expect(await marks.unavailable() == StoredPrivacyMarks.stillChecking)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // A day mark only held in this process counts the same.
        try library.unmarkDay("2026-12-02")
        #expect(await marks.unavailable() == nil)
        let held = PrivateMarkSet(dayMarks: [PrivateDayMark(day: "2026-12-02", timeZone: "UTC", shown: day("2026-12-02", in: utc))])
        pending.hold(held, key: "d:held")
        #expect(await marks.unavailable() == StoredPrivacyMarks.stillChecking)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // Before the first scan of a launch there is no index at all.
        let cold = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: known(pages(0, 3))]),
                                      archive: ArchivePageIndex(), pending: pending)
        #expect(await cold.unavailable() == StoredPrivacyMarks.stillChecking)
    }

    // MARK: Marks still being written (Codex round 3, D; Codex round 4, H and I; Gemini round 4, 4)

    /// A mark the owner has made counts before its write lands. It is dropped only once a read of the
    /// file shows it, or the owner turns the switch off: a read that started before the write (a tap
    /// during a reload) leaves it held, and so does a failed write.
    @Test func aHeldMarkLastsUntilTheFileHoldsItOrTheOwnerTurnsItOff() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let id = "dev:1:e1:0:0"
        let marks = noSources(library, pending: pending)
        let start = pending.generation
        pending.hold(PrivateMarkSet(recordingRanges: [pages(0, 3)]), key: "r:" + id)
        #expect(pending.generation != start)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // A reload that read the file before the write: the hold stays.
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isHeld(key: "r:" + id))
        // The write fails (here: it never happens). The hold stays, and the recording stays Private.
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // A write with less audio than held does not settle it; the full write does.
        try library.setPrivate(true, recording: id, lastPage: 2)
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isHeld(key: "r:" + id))
        try library.setPrivate(true, recording: id, lastPage: 3)
        let generation = pending.generation
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        #expect(pending.generation == generation)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // On, off and on again: a read from before the last write shows the mark from the first time.
        // While that switch's write is still waiting, the read settles nothing for it.
        pending.hold(PrivateMarkSet(recordingRanges: [pages(0, 3)]), key: "r:" + id)
        pending.settle(with: try library.loadPrivateMarks(), waiting: ["r:" + id])
        #expect(pending.isHeld(key: "r:" + id))
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        // The owner turns a held switch off: the hold goes at once.
        pending.hold(PrivateMarkSet(recordingRanges: [pages(9, 9)]), key: "r:nine")
        pending.release(key: "r:nine")
        #expect(await marks.privateRecordings(among: ["dev:1:e1:9:0"]).isEmpty)
    }

    /// Codex round 4, H for holds: turning a recording off subtracts only its audio from held marks.
    @Test func turningARecordingOffSubtractsOnlyItsAudioFromHolds() {
        let pending = PendingPrivateMarks()
        pending.hold(PrivateMarkSet(recordingRanges: [pages(10, 20)]), key: "r:old")
        pending.hold(PrivateMarkSet(recordingRanges: [pages(16, 20, session: 2)]), key: "r:other")
        let before = pending.generation
        pending.subtract(pages(16, 20))
        #expect(pending.generation != before)
        #expect(pending.snapshot.recordingRanges == [run(at(10), at(16)), pages(16, 20, session: 2)])
        // Nothing held there: nothing changes.
        let unchanged = pending.generation
        pending.subtract(pages(40, 41))
        #expect(pending.generation == unchanged)
        pending.subtract(pages(10, 15))
        #expect(pending.isHeld(key: "r:old") == false)
        #expect(pending.isHeld(key: "r:other"))
    }

    /// Gemini round 4, 4, and Codex round 5, 2: day holds are matched by exact identity. Turning the day
    /// off as listed in Chicago drops the Chicago hold and keeps a hold for the same day name listed in
    /// Los Angeles.
    @Test func turningADayOffKeepsAHoldForTheSameNameInAnotherZone() {
        let pending = PendingPrivateMarks()
        let inChicago = PrivateDayMark(day: "2026-12-02", timeZone: "America/Chicago", shown: day("2026-12-02", in: chicago))
        let inLA = PrivateDayMark(day: "2026-12-02", timeZone: "America/Los_Angeles", shown: day("2026-12-02", in: losAngeles))
        pending.hold(PrivateMarkSet(dayMarks: [inChicago]), key: "d:chicago")
        pending.hold(PrivateMarkSet(dayMarks: [inLA]), key: "d:la")
        pending.releaseDay("2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        #expect(pending.snapshot.dayMarks == [inLA])
        #expect(pending.snapshot.covers(day: "2026-12-02", shown: day("2026-12-02", in: losAngeles)))
        #expect(!pending.snapshot.covers(day: "2026-12-02", shown: day("2026-12-02", in: chicago)))
        // The library does the same for saved marks.
        var saved = PrivateMarkSet(dayMarks: [inChicago, inLA])
        saved.unmarkDay("2026-12-02", shown: day("2026-12-02", in: losAngeles), timeZone: "America/Los_Angeles")
        #expect(saved.dayMarks == [inChicago])
    }

    /// Codex round 4, I (Codex 5): a failed write keeps the mark held for this process, so exports
    /// leave the recording out, but once a read after the write arrives the switch shows the file's
    /// state, with a message that the mark was not saved and is protected only until Keeper closes. A
    /// later successful write clears the message.
    @Test func aFailedWriteShowsTheDiskStateWithAMessage() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let id = "dev:1:e1:16:37"
        let two = run(at(16, 37), at(20, PagePosition.endOfPage))
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: known(two)]),
                                       archive: ArchivePageIndex(), pending: pending)
        var switches = PrivateSwitches()
        let subject = PrivateSwitches.Subject.recording(two)
        // The tap: the switch shows on and the mark is held before anything is written.
        let change = switches.request(true, subject)
        pending.hold(PrivateMarkSet(recordingRanges: [two]), key: subject.key)
        var disk = try library.loadPrivateMarks()
        #expect(switches.isOn(subject, marks: disk))
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // The write fails. A read that started before it finished changes nothing.
        switches.written(change, true, subject, failure: "The disk is full")
        switches.loaded(written: change - 1)
        #expect(switches.isOn(subject, marks: disk))
        // A read after it: the switch shows the file, which holds no mark, and says why.
        disk = try library.loadPrivateMarks()
        switches.loaded(written: switches.changesWritten)
        pending.settle(with: disk, waiting: switches.waiting)
        #expect(!switches.isOn(subject, marks: disk))
        #expect(switches.problem(subject) == "Private wasn't saved: The disk is full. It's protected until Keeper closes. Try again.")
        // The neighbour sharing page 16 shares neither the message nor the switch state.
        let one = PrivateSwitches.Subject.recording(run(at(10), at(16, 37)))
        #expect(switches.problem(one) == nil)
        #expect(!switches.isOn(one, marks: disk))
        // Still protected in this process.
        #expect(pending.isHeld(key: subject.key))
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // Trying again succeeds: the message goes, the file holds the mark, the hold settles.
        let retry = switches.request(true, subject)
        try library.setPrivate(true, range: two)
        switches.written(retry, true, subject, failure: nil)
        disk = try library.loadPrivateMarks()
        switches.loaded(written: switches.changesWritten)
        pending.settle(with: disk, waiting: switches.waiting)
        #expect(switches.isOn(subject, marks: disk))
        #expect(switches.problem(subject) == nil)
        #expect(pending.isEmpty)
        // A failed turn-off says so; a saved turn-off over the same audio clears it.
        let off = switches.request(false, subject)
        switches.written(off, false, subject, failure: "The disk is full.")
        #expect(switches.problem(subject) == "Private wasn't turned off: The disk is full. Try again.")
        let offAgain = switches.request(false, .recording(pages(10, 20)))
        switches.written(offAgain, false, .recording(pages(10, 20)), failure: nil)
        #expect(switches.problem(subject) == nil)
    }

    /// Codex 7 (round 4, I) and Gemini round 4, 4: a day switch is keyed by its exact listed hours. A
    /// day held or failed as listed in Chicago does not show the same day name listed in Los Angeles as
    /// on, and its message stays with the Chicago listing.
    @Test func aDaySwitchShowsItsOwnIntervalOnly() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        var switches = PrivateSwitches()
        let inChicago = PrivateSwitches.Subject.day("2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let inLA = PrivateSwitches.Subject.day("2026-12-02", shown: day("2026-12-02", in: losAngeles), timeZone: "America/Los_Angeles")
        let change = switches.request(true, inChicago)
        let disk = try library.loadPrivateMarks()
        #expect(switches.isOn(inChicago, marks: disk))
        #expect(!switches.isOn(inLA, marks: disk))
        switches.written(change, true, inChicago, failure: "The disk is full.")
        switches.loaded(written: switches.changesWritten)
        #expect(!switches.isOn(inChicago, marks: disk))
        #expect(switches.problem(inChicago) != nil)
        #expect(switches.problem(inLA) == nil)
        // Saved in Chicago: only the Chicago listing shows on.
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let saved = try library.loadPrivateMarks()
        #expect(switches.isOn(inChicago, marks: saved))
        #expect(!switches.isOn(inLA, marks: saved))
        #expect(inChicago.key != inLA.key)
    }

    @Test func theStoredMarksTreatIDsNotInKeepersFormAsPrivate() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = noSources(library)
        #expect(await marks.privateRecordings(among: ["dev:1:e1:0:0", "rec-A", "dev:1:e1:0:0 "]) == ["rec-A", "dev:1:e1:0:0 "])
    }

    @Test func anUnreadableMarksFileMakesEverythingPrivateAndIsKept() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "x:1:e1:0:0")
        let file = library.directory.appending(path: "private-marks.json")
        let range = #"{"device": "dev", "session": 1, "epoch": "e1", "start": {"page": 5, "packet": 0}, "end": {"page": 5, "packet": 9}}"#
        let bads = [
            #"{"schema": 1, "days": [], "days": [], "recordings": []}"#,
            #"{"schema": 5, "days": [], "recordings": []}"#,
            "not json",
            // Review item 7: values the write API refuses are refused on reading too.
            #"{"schema": 1, "days": ["2026-12-01\n"], "recordings": []}"#,
            #"{"schema": 1, "days": ["2026-02-30"], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01 "}], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01", "timeZone": "America/Chicago\n"}], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01", "timeZone": ""}], "recordings": []}"#,
            #"{"schema": 2, "days": [], "recordings": [""]}"#,
            #"{"schema": 2, "days": [], "recordings": ["a\nb"]}"#,
            // Codex P2-5: an ID not in Keeper's form fails the whole file, valid entries included.
            #"{"schema": 2, "days": [], "recordings": ["dev:1:e1:0:0", "rec-A"]}"#,
            #"{"schema": 2, "days": [], "recordings": ["dev:1:e1:0:0 "]}"#,
            #"{"schema": 2, "days": [], "recordings": [" dev:1:e1:0:0"]}"#,
            #"{"schema": 2, "days": [], "recordings": ["dev:1:e1:0"]}"#,
            #"{"schema": 2, "days": [], "recordings": ["dev:1:e1:0:x"]}"#,
            #"{"schema": 1, "days": [], "recordings": ["dev:1:e1:0:"]}"#,
            // Schema 3: intervals and pages are checked too.
            #"{"schema": 2, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817862400}], "recordings": []}"#,
            #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000}], "recordings": []}"#,
            #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817776000}], "recordings": []}"#,
            #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817948800}], "recordings": []}"#,
            #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 700000000, "end": 700086400}], "recordings": []}"#,
            // Codex round 4, 8: a zone-less mark may not carry an interval.
            #"{"schema": 3, "days": [{"day": "2026-12-01", "start": 817776000, "end": 817862400}], "recordings": []}"#,
            #"{"schema": 4, "days": [{"day": "2026-12-01", "start": 817776000, "end": 817862400}], "recordings": []}"#,
            #"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:5:0", "lastPage": 4}]}"#,
            #"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:5:0"}, {"id": "dev:1:e1:5:0", "lastPage": 6}]}"#,
            #"{"schema": 3, "days": [], "recordings": ["dev:1:e1:5:0"]}"#,
            // Schema 4: ranges are checked too.
            #"{"schema": 4, "days": [], "recordings": ["dev:1:e1:5:0"]}"#,
            #"{"schema": 4, "days": [], "recordings": [{"device": "dev", "session": 1, "epoch": "e1", "start": {"page": 5, "packet": 9}, "end": {"page": 5, "packet": 9}}]}"#,
            #"{"schema": 4, "days": [], "recordings": [{"device": "dev x", "session": 1, "epoch": "e1", "start": {"page": 5, "packet": 0}, "end": {"page": 6, "packet": 0}}]}"#,
            #"{"schema": 4, "days": [], "recordings": [{"device": "dev", "session": 1, "epoch": "e1", "start": {"page": 5, "packet": 0}}]}"#,
            #"{"schema": 4, "days": [], "recordings": [{"device": "dev", "session": -1, "epoch": "e1", "start": {"page": 5, "packet": 0}, "end": {"page": 6, "packet": 0}}]}"#,
        ]
        for bad in bads {
            try Data(bad.utf8).write(to: file)
            #expect(throws: (any Error).self, "\(bad)") { try library.loadPrivateMarks() }
            let marks = noSources(library)
            #expect(await marks.privateRecordings(among: ["a:1:e1:0:0", "b:1:e1:0:0"]) == ["a:1:e1:0:0", "b:1:e1:0:0"])
            // Never rewritten until fixed or removed.
            #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "y:1:e1:0:0") }
            #expect(try Data(contentsOf: file) == Data(bad.utf8))
        }
        // Good schema 3 and schema 4 files read back exactly.
        let good3 = #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817862400}], "recordings": [{"id": "dev:1:e1:5:0", "lastPage": 9}]}"#
        try Data(good3.utf8).write(to: file)
        let read = try library.loadPrivateMarks()
        #expect(read.coveredIntervals == [day("2026-12-01", in: utc)])
        #expect(read.recordingRanges == [pages(5, 9)])
        try Data(#"{"schema": 4, "days": [], "recordings": [\#(range)]}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().recordingRanges == [run(at(5), at(5, 9))])
    }

    @Test func onlyRealDaysAndIDsCanBeMarked() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        for name in ["2026-1-01", "../x", "", "2026-12-01\n", "２０２６-12-01", "2026-02-30", "2026-13-01", "2026-12-00"] {
            #expect(throws: (any Error).self) { try library.setPrivate(true, day: name, timeZone: chicago) }
        }
        // An interval that is not the day's is refused.
        #expect(throws: (any Error).self) {
            try library.setPrivate(true, day: "2026-12-01", shown: day("2026-11-20", in: utc), timeZone: "UTC")
        }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "a\nb") }
        // Codex P2-5: only Keeper's own form, `device:session:epoch:page:packet`.
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "rec-A") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "dev:1:e1:0:0 ") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "dev:1:e1:0") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "dev:1:e1:0:x") }
        // A last page before the first, and an empty or misnamed range, are refused.
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "dev:1:e1:5:0", lastPage: 4) }
        #expect(throws: (any Error).self) { try library.setPrivate(true, range: run(at(5, 9), at(5, 9))) }
        #expect(throws: (any Error).self) {
            try library.setPrivate(true, range: RecordingRange(device: "dev x", session: 1, epoch: "e1", start: at(0), end: at(1)))
        }
        #expect(try library.loadPrivateMarks().isEmpty)
        try library.setPrivate(true, recording: "dev-1:7:e1:3:42")
        #expect(try library.loadPrivateMarks().recordingRanges == [try #require(RecordingRange(recordingID: "dev-1:7:e1:3:42"))])
    }

    // MARK: The shared source check

    @Test func theSourceCheckLeavesOutPrivateAndUnknownSources() async {
        let items = [
            SourcedItem(sources: ["a:1:e1:0:0"], value: 1),
            SourcedItem(sources: ["b:1:e1:0:0"], value: 2),
            SourcedItem(sources: [], value: 3),          // unknown source: Private
            SourcedItem(sources: ["a:1:e1:0:0", "c:1:e1:0:0"], value: 4),  // derived from a Private recording
            SourcedItem(sources: ["c:1:e1:0:0"], value: 5),
        ]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: ["b:1:e1:0:0"]))
        #expect(result.allowed.map(\.value) == [1, 4, 5])
        #expect(result.leftOut == 2)
        #expect(result.privateRecordings == ["b:1:e1:0:0"])
        #expect(result.allowedSources == ["a:1:e1:0:0", "c:1:e1:0:0"])
    }

    /// Second review G6: a source ID Keeper could never mark counts as Private.
    @Test func theSourceCheckTreatsUnmarkableIDsAsPrivate() async {
        let long = String(repeating: "x", count: 513)
        let items = [
            SourcedItem(sources: ["ok:1:e1:0:0"], value: 1),
            SourcedItem(sources: [""], value: 2),
            SourcedItem(sources: ["a\nb"], value: 3),
            SourcedItem(sources: [long], value: 4),
            SourcedItem(sources: ["ok:1:e1:0:0", "line\u{2028}break"], value: 5),
        ]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: []))
        #expect(result.allowed.map(\.value) == [1])
        #expect(result.leftOut == 4)
    }

    @Test func theSourceCheckReadsTheMarksAsTheyStandNow() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = noSources(library)
        let items = [SourcedItem(sources: ["a:1:e1:0:0"], value: "x")]
        #expect(await SourceCheck.filter(items, marks: marks).allowed.count == 1)
        try library.setPrivate(true, recording: "a:1:e1:0:0")
        #expect(await SourceCheck.filter(items, marks: marks).allowed.isEmpty)
    }

    @Test func theGateViewOfItems() {
        #expect(SourceCheck.textSources(of: [SourcedItem<Int>]()) == .ownerTextOnly)
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a:1:e1:0:0"], value: 1), SourcedItem(sources: ["b:1:e1:0:0"], value: 2)]) == .recordings(["a:1:e1:0:0", "b:1:e1:0:0"]))
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a:1:e1:0:0"], value: 1), SourcedItem(sources: [], value: 2)]) == .unknown)
    }

    // MARK: Shortcuts setting

    /// Review item 6: "Let Shortcuts get transcripts without asking" is off by default and a policy
    /// file (a change bumps the revision); a damaged file means asking and is never rewritten.
    @Test func theShortcutsSettingDefaultsOffAndBumpsTheRevision() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(try library.loadShortcutSettings() == AssistantLibrary.ShortcutSettings())
        #expect(!library.shortcutsMayGetTranscriptsWithoutAsking)
        let start = library.settingsRevision
        try library.setShortcutsGetTranscriptsWithoutAsking(true)
        #expect(library.settingsRevision > start)
        #expect(AssistantLibrary(support: support).shortcutsMayGetTranscriptsWithoutAsking)
        let on = library.settingsRevision
        try library.setShortcutsGetTranscriptsWithoutAsking(true)
        #expect(library.settingsRevision == on)
        let file = library.directory.appending(path: "shortcut-settings.json")
        let bads = [#"{"schema": 1, "getTranscriptsWithoutAsking": true, "getTranscriptsWithoutAsking": true}"#,
                    #"{"schema": 2, "getTranscriptsWithoutAsking": true}"#, "true"]
        for bad in bads {
            try Data(bad.utf8).write(to: file)
            #expect(!library.shortcutsMayGetTranscriptsWithoutAsking)
            #expect(throws: (any Error).self) { try library.setShortcutsGetTranscriptsWithoutAsking(false) }
            #expect(try Data(contentsOf: file) == Data(bad.utf8))
        }
    }

    // MARK: AI notes

    @Test func aiNotesPersistAndSearch() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let (note, truncated) = try AINoteRules.make(text: "  You promised Maria the repair list.  ", title: "Promises\nyesterday",
                                                    source: "ChatGPT", day: "2026-12-01", now: now)
        #expect(!truncated)
        #expect(note.title == "Promises yesterday")
        #expect(note.text == "You promised Maria the repair list.")
        #expect(note.sourceLabel == "AI note · from ChatGPT")
        try library.addAINote(note)
        let other = try AINoteRules.make(text: "Café plans", title: nil, source: nil, day: "2026-12-02", now: now).note
        try library.addAINote(other)
        let reread = try AssistantLibrary(support: support).loadAINotes()
        #expect(reread.map(\.id) == [note.id, other.id])
        #expect(reread[1].source == AINoteRules.defaultSource)
        #expect(AINoteRules.days(matching: "maria REPAIR", in: reread) == ["2026-12-01"])
        #expect(AINoteRules.days(matching: "cafe", in: reread) == ["2026-12-02"])
        #expect(AINoteRules.days(matching: "", in: reread).isEmpty)
        try library.deleteAINote(id: note.id)
        #expect(try library.loadAINotes().map(\.id) == [other.id])
        // AI notes are not a policy file: saving one never invalidates a gate decision.
        let revision = library.settingsRevision
        try library.addAINote(note)
        #expect(library.settingsRevision == revision)
    }

    @Test func aiNoteRulesCapAndRefuse() throws {
        let now = Date()
        let long = String(repeating: "a", count: AINoteRules.maximumTextCharacters + 5)
        let made = try AINoteRules.make(text: long, title: nil, source: nil, day: "2026-12-01", now: now)
        #expect(made.truncated)
        #expect(made.note.text.hasPrefix(String(repeating: "a", count: AINoteRules.maximumTextCharacters)))
        #expect(made.note.text.contains("Keeper kept the first"))
        #expect(throws: (any Error).self) { try AINoteRules.make(text: "  \n ", title: nil, source: nil, day: "2026-12-01", now: now) }
        #expect(throws: (any Error).self) { try AINoteRules.make(text: "x", title: nil, source: nil, day: "bad", now: now) }
    }

    static let endpoint = "https://api.example.invalid"
    static let config = """
        { "schema": 1, "monthlyBudgetUSD": 10,
          "providers": [
            { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "\(endpoint)", "auth": "x-api-key",
              "models": [{ "id": "big", "context": 100000, "price": { "in": 1, "out": 1 } }] } ],
          "routes": {} }
        """
}

@Test func localCalendarRequiresEveryKnownPageOfTheLegacyRevision() {
    let id = "dev:1:e1:1:0"
    for revision: String? in [nil, "1:2:1", "1:0:0", "2:2:1"] {
        #expect(!TranscriptSource.hasCalendarDate(recordingID: id, revision: revision) { _, _ in true })
    }
    #expect(TranscriptSource.hasCalendarDate(recordingID: id, revision: "1:1:1") { _, index in index == 1 })
    #expect(!TranscriptSource.hasCalendarDate(recordingID: id, revision: "1:2:2") { _, index in index == 1 })
}
