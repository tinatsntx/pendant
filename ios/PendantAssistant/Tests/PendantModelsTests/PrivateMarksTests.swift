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

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingPages {
    RecordingPages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

/// An audio archive a test can change between checks, resolved the way Keeper resolves it.
private final class ArchiveBox: RecordingCoverageSource, @unchecked Sendable {
    private let lock = NSLock()
    private var archive: [ArchivedRecording]?
    private let transcripts: [String: TranscriptExtent]
    init(_ archive: [ArchivedRecording]?, transcripts: [String: TranscriptExtent] = [:]) {
        self.archive = archive
        self.transcripts = transcripts
    }
    func set(_ archive: [ArchivedRecording]?) { lock.withLock { self.archive = archive } }
    func coverage(of recordingIDs: Set<String>) async -> [String: RecordingCoverage] {
        let archive = lock.withLock { self.archive }
        return RecordingCoverageResolver.coverage(of: recordingIDs, archive: archive, transcripts: transcripts)
    }
}

/// Phase 2b: Private marks stored in Assistant Library and the shared source check (§4.3).
@Suite struct PrivateMarksTests {
    private func library() -> (AssistantLibrary, URL) {
        let support = FileManager.default.temporaryDirectory.appending(path: "marks-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (AssistantLibrary(support: support), support)
    }

    @Test func marksPersistAcrossInstances() throws {
        let (first, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(try first.loadPrivateMarks() == PrivateMarkSet())
        try first.setPrivate(true, day: "2026-12-01", shown: day("2026-12-01", in: chicago), timeZone: "America/Chicago")
        try first.setPrivate(true, recording: "rec-A:1:e1:0:0", lastPage: 4)
        let second = AssistantLibrary(support: support)
        #expect(try second.loadPrivateMarks() == PrivateMarkSet(
            dayMarks: [PrivateDayMark(day: "2026-12-01", timeZone: "America/Chicago", shown: day("2026-12-01", in: chicago))],
            recordings: ["rec-A:1:e1:0:0"], lastPages: ["rec-A:1:e1:0:0": 4]))
        // Marking the same day as listed in another zone adds that interval; unmarking removes the day.
        try second.setPrivate(true, day: "2026-12-01", timeZone: losAngeles)
        #expect(try second.loadPrivateMarks().dayMarks.count == 2)
        try second.unmarkDay("2026-12-01")
        #expect(try first.loadPrivateMarks() == PrivateMarkSet(recordings: ["rec-A:1:e1:0:0"], lastPages: ["rec-A:1:e1:0:0": 4]))
        let text = try String(contentsOf: first.directory.appending(path: "private-marks.json"), encoding: .utf8)
        #expect(text.contains(#""schema" : 3"#))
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
        let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]))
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

    /// Codex round 3, E (and Gemini 1): a Private toggle used to move the gate's revision by the pending
    /// marks' generation while model lists stayed stamped with the settings revision, so provider setup
    /// was refused with `policyChanged` until relaunch. The gate and the catalog now share the settings
    /// revision; only hand-off text also moves with marks still being written.
    @Test func aPrivateToggleLeavesTheGateAndModelListsInStep() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]), pending: pending)
        let gate = marks.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        // The owner turns a switch on: the mark is held, then written, then the file is read back.
        let handoffBefore = marks.handoffRevision()
        pending.hold(PrivateMarkSet(recordings: ["rec-A:1:e1:0:0"]), key: "r:rec-A:1:e1:0:0")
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
        pending.hold(PrivateMarkSet(recordings: ["rec-B:1:e1:0:0"]), key: "r:rec-B:1:e1:0:0")
        #expect(await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false)).foreground == nil)
        try library.setPrivate(true, recording: "rec-B:1:e1:0:0")
        #expect(await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false)).foreground == .policyChanged)
        let fresh = try #require(try library.loadCatalog(defaults: Data(Self.config.utf8)).provider("cloud"))
        #expect(await gate.verdicts(provider: fresh, url: url, purpose: .setup(background: false)).foreground == nil)
        // A held mark already counts for the gate's privacy check.
        pending.hold(PrivateMarkSet(recordings: ["rec-C:1:e1:0:0"]), key: "r:rec-C:1:e1:0:0")
        let held = await gate.verdicts(provider: fresh, url: url,
                                       purpose: .feature(.ask, background: false, sources: .recordings(["rec-C:1:e1:0:0"])))
        #expect(held.foreground == .privateMaterial)
    }

    @Test func aRecordingIsPrivateThroughItsDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        let spans = FixedRecordingCoverage([
            "a:1:e1:0:0": span("2026-12-01T15:00:00Z", "2026-12-01T16:00:00Z"),
            "b:1:e1:0:0": span("2026-12-02T15:00:00Z", "2026-12-02T16:00:00Z"),
            // Starts the evening before and runs into Dec 1 in Chicago.
            "c:1:e1:0:0": span("2026-12-01T05:00:00Z", "2026-12-01T06:30:00Z"),
        ])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        let all: Set<String> = ["a:1:e1:0:0", "b:1:e1:0:0", "c:1:e1:0:0", "unplaced:1:e1:0:0"]
        // "unplaced" has no known coverage while a day is marked, so it counts as Private.
        #expect(await marks.privateRecordings(among: all) == ["a:1:e1:0:0", "c:1:e1:0:0", "unplaced:1:e1:0:0"])
        try library.unmarkDay("2026-12-01")
        // With nothing marked, coverage does not matter.
        #expect(await marks.privateRecordings(among: all).isEmpty)
    }

    /// Review item 2: one passage from 23:59:55 to 00:00:10 makes its recording Private when the
    /// second day is marked, though it starts on the first.
    @Test func aPassageAcrossMidnightIsPrivateThroughEitherDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        // 23:59:55 to 00:00:10 in Chicago, Dec 1 to Dec 2.
        let spans = FixedRecordingCoverage(["night:1:e1:0:0": span("2026-12-02T05:59:55Z", "2026-12-02T06:00:10Z")])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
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
    /// 00:01, is Private when the day it started on is marked: its span starts at the recording's start.
    @Test func silenceBeforeMidnightStillCountsForThatDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let spans = FixedRecordingCoverage(["quiet:1:e1:0:0": span("2026-12-02T05:55:00Z", "2026-12-02T06:01:10Z")])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["quiet:1:e1:0:0"]) == ["quiet:1:e1:0:0"])
    }

    // MARK: Day marks store the interval the owner saw (Codex round 3, A)

    /// A day marked as listed in Chicago covers exactly the hours listed under it, wherever the iPhone
    /// is later. Nothing about the current zone or the store's zone enters the check.
    @Test func aDayMarkCoversTheIntervalItWasListedWith() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let spans = FixedRecordingCoverage([
            "chicago-night:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 00:15 Dec 2 Chicago
            "la-late:1:e1:0:0": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z"),       // 01:30 Dec 3 Chicago
            "later:1:e1:0:0": span("2026-12-03T12:00:00Z", "2026-12-03T12:10:00Z"),
        ])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        #expect(await marks.privateRecordings(among: Set(spans.coverage.keys)) == ["chicago-night:1:e1:0:0"])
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
        let spans = FixedRecordingCoverage([
            "dev:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 22:15 Dec 1 LA
            "dev:1:e1:1:0": span("2026-12-01T06:30:00Z", "2026-12-01T06:40:00Z"), // 00:30 Dec 1 Chicago, 22:30 Nov 30 LA
        ])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        #expect(await marks.privateRecordings(among: Set(spans.coverage.keys)) == ["dev:1:e1:0:0"])
    }

    /// Second Gemini scenario: a day marked in Chicago, then a trip to Los Angeles and back. The mark
    /// covers the Chicago day's hours throughout, the same before, during and after the trip.
    @Test func anExistingMarkIsTheSameBeforeDuringAndAfterTravel() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", shown: day("2026-12-02", in: chicago), timeZone: "America/Chicago")
        let spans = FixedRecordingCoverage([
            "dev:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 00:15 Dec 2 Chicago
            "dev:1:e1:1:0": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z"), // 01:30 Dec 3 Chicago
        ])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        let all = Set(spans.coverage.keys)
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
    /// the source: the marks file may not read the current zone.
    @Test func thePrivacyCheckReadsNoTimeZone() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/PendantModels/PrivateMarks.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        for forbidden in ["TimeZone.current", ".autoupdatingCurrent", "NSTimeZone", "TimeZone.default", "timeZone: {"] {
            #expect(!source.contains(forbidden), "PrivateMarks.swift reads \(forbidden)")
        }
    }

    /// Older marks: a schema 1 file has bare day names, which cover the date in every zone, from 14
    /// hours before its UTC start to 14 hours after its UTC end; a schema 2 day with a zone covers that
    /// zone's day. A later change writes schema 3 and keeps them as they were.
    @Test func olderMarksKeepTheirFailSafe() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "seed:1:e1:0:0")
        let file = library.directory.appending(path: "private-marks.json")
        try Data(#"{"schema": 1, "days": ["2026-12-02"], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"]))
        let spans = FixedRecordingCoverage([
            "chicago-night:1:e1:0:0": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"),
            "kiritimati-start:1:e1:0:0": span("2026-12-01T10:00:00Z", "2026-12-01T10:05:00Z"), // Dec 2 00:00 at UTC+14
            "baker-end:1:e1:0:0": span("2026-12-03T11:55:00Z", "2026-12-03T11:59:00Z"),        // Dec 2 23:55 at UTC-12
            "before:1:e1:0:0": span("2026-12-01T09:00:00Z", "2026-12-01T09:59:00Z"),
            "after:1:e1:0:0": span("2026-12-03T14:01:00Z", "2026-12-03T14:30:00Z"),
        ])
        let marks = StoredPrivacyMarks(library: library, coverage: spans)
        #expect(await marks.privateRecordings(among: Set(spans.coverage.keys))
            == ["chicago-night:1:e1:0:0", "kiritimati-start:1:e1:0:0", "baker-end:1:e1:0:0"])
        try library.setPrivate(true, recording: "r:1:e1:0:0")
        let rewritten = try String(contentsOf: file, encoding: .utf8)
        #expect(rewritten.contains(#""schema" : 3"#))
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"], recordings: ["r:1:e1:0:0"]))
        // Schema 2: a zone and no interval covers that zone's day; an unknown zone covers every zone.
        try Data(#"{"schema": 2, "days": [{"day": "2026-12-02", "timeZone": "America/Chicago"}], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().coveredIntervals == [day("2026-12-02", in: chicago)])
        try Data(#"{"schema": 2, "days": [{"day": "2026-12-02", "timeZone": "Mars/Olympus_Mons"}], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks().coveredIntervals == [PrivateDayMark.everyZone("2026-12-02")!])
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

    // MARK: Recording marks survive regrouping (Codex round 3, C)

    /// A recording marked while it was pages 16 to 20 is later merged, when the missing page 15
    /// arrives, into the recording that started at page 10. Its ID disappears from the archive. The
    /// merged recording (under the first one's ID) holds the marked pages, so it is Private, and so is
    /// any transcript still saved under the old ID.
    @Test func aMarkedRecordingStaysPrivateAfterItIsMergedIntoAnEarlierOne() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let a = "dev:1:e1:10:0", b = "dev:1:e1:16:0"
        let hour = span("2026-12-01T10:00:00Z", "2026-12-01T11:00:00Z")
        let beforeMerge = [ArchivedRecording(id: a, pages: pages(10, 14), span: hour),
                           ArchivedRecording(id: b, pages: pages(16, 20), span: hour)]
        let afterMerge = [ArchivedRecording(id: a, pages: pages(10, 20), span: hour)]
        try library.setPrivate(true, recording: b, lastPage: 20)
        let archive = ArchiveBox(beforeMerge)
        let marks = StoredPrivacyMarks(library: library, coverage: archive)
        #expect(await marks.privateRecordings(among: [a, b]) == [b])
        archive.set(afterMerge)
        #expect(await marks.privateRecordings(among: [a, b]) == [a, b])
        // A mark from an older file, with no last page, still covers its first page.
        let file = library.directory.appending(path: "private-marks.json")
        try Data(#"{"schema": 2, "days": [], "recordings": ["dev:1:e1:16:0"]}"#.utf8).write(to: file)
        #expect(await marks.privateRecordings(among: [a]) == [a])
    }

    /// The reverse: the earlier recording was marked at pages 10 to 14. After the merge, a transcript
    /// still saved under the later recording's old ID resolves to the merged recording, whose pages
    /// include the marked ones, so it is Private too.
    @Test func aTranscriptUnderAMergedAwayIDFollowsItsPages() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let a = "dev:1:e1:10:0", b = "dev:1:e1:16:0"
        let hour = span("2026-12-01T10:00:00Z", "2026-12-01T11:00:00Z")
        try library.setPrivate(true, recording: a, lastPage: 14)
        let archive = ArchiveBox([ArchivedRecording(id: a, pages: pages(10, 14), span: hour),
                                  ArchivedRecording(id: b, pages: pages(16, 20), span: hour)])
        let marks = StoredPrivacyMarks(library: library, coverage: archive)
        #expect(await marks.privateRecordings(among: [b]).isEmpty)
        archive.set([ArchivedRecording(id: a, pages: pages(10, 20), span: hour)])
        #expect(await marks.privateRecordings(among: [b]) == [b])
        // Another session's pages are never confused with these.
        #expect(await marks.privateRecordings(among: ["dev:2:e1:16:0"]).isEmpty)
    }

    /// Turning a recording's switch off removes every mark that keeps it Private: its own and any
    /// other recording's mark whose pages it now holds.
    @Test func unmarkingARecordingRemovesMarksCoveringItsPages() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "dev:1:e1:16:0", lastPage: 20)
        try library.setPrivate(true, recording: "dev:2:e1:16:0", lastPage: 20)
        let merged = pages(10, 20)
        #expect(try library.loadPrivateMarks().covers(recording: "dev:1:e1:10:0", pages: merged))
        try library.setPrivate(false, recording: "dev:1:e1:10:0", pages: merged)
        let left = try library.loadPrivateMarks()
        #expect(!left.covers(recording: "dev:1:e1:10:0", pages: merged))
        #expect(left.recordings == ["dev:2:e1:16:0"])
    }

    // MARK: Coverage comes from the archive at check time (Codex round 3, B)

    /// A recording that grows past midnight under the same ID. Its transcript was made before it grew
    /// and ends at 23:50; the archive, refreshed since, shows audio until 00:30. With Dec 2 marked, the
    /// recording is Private as soon as the archive shows the growth.
    @Test func aRecordingThatGrowsPastMidnightBecomesPrivate() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", timeZone: utc)
        let id = "dev:1:e1:0:0"
        let transcript = TranscriptExtent(span: span("2026-12-01T23:00:00Z", "2026-12-01T23:50:00Z"), lastPage: 3)
        let archive = ArchiveBox([ArchivedRecording(id: id, pages: pages(0, 3), span: transcript.span)], transcripts: [id: transcript])
        let marks = StoredPrivacyMarks(library: library, coverage: archive)
        #expect(await marks.privateRecordings(among: [id]).isEmpty)
        archive.set([ArchivedRecording(id: id, pages: pages(0, 9), span: span("2026-12-01T23:00:00Z", "2026-12-02T00:30:00Z"))])
        #expect(await marks.privateRecordings(among: [id]) == [id])
    }

    /// Without the archive (not indexed yet in this run), the transcript's span is widened by a day,
    /// since the audio may have run on past what the transcript knows.
    @Test func withoutTheArchiveTheTranscriptIsWidenedByADay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", timeZone: utc)
        let id = "dev:1:e1:0:0"
        let transcript = TranscriptExtent(span: span("2026-12-01T23:00:00Z", "2026-12-01T23:50:00Z"), lastPage: 3)
        let unindexed = ArchiveBox(nil, transcripts: [id: transcript])
        #expect(await StoredPrivacyMarks(library: library, coverage: unindexed).privateRecordings(among: [id]) == [id])
        let indexed = ArchiveBox([ArchivedRecording(id: id, pages: pages(0, 3), span: transcript.span)], transcripts: [id: transcript])
        #expect(await StoredPrivacyMarks(library: library, coverage: indexed).privateRecordings(among: [id]).isEmpty)
    }

    @Test func theResolverRules() {
        let hour = span("2026-12-01T10:00:00Z", "2026-12-01T11:00:00Z")
        let later = span("2026-12-01T10:30:00Z", "2026-12-01T12:00:00Z")
        let archive = [ArchivedRecording(id: "dev:1:e1:10:0", pages: pages(10, 20), span: hour)]
        let transcripts = [
            "dev:1:e1:10:0": TranscriptExtent(span: later, lastPage: 22),
            "dev:1:e1:16:0": TranscriptExtent(span: hour, lastPage: 18),
            "dev:1:e1:40:0": TranscriptExtent(span: hour, lastPage: 41),
        ]
        let ids: Set<String> = ["dev:1:e1:10:0", "dev:1:e1:16:0", "dev:1:e1:40:0", "dev:1:e1:50:0", "not an id"]
        let found = RecordingCoverageResolver.coverage(of: ids, archive: archive, transcripts: transcripts)
        // Listed: the archive joined with the transcript, which may name pages since gone.
        #expect(found["dev:1:e1:10:0"] == RecordingCoverage(span: span("2026-12-01T10:00:00Z", "2026-12-01T12:00:00Z"), pages: pages(10, 22)))
        // Merged away: the recording now holding its first page.
        #expect(found["dev:1:e1:16:0"] == RecordingCoverage(span: hour, pages: pages(10, 20)))
        // Not in the archive: the transcript, its end widened by the allowance.
        #expect(found["dev:1:e1:40:0"] == RecordingCoverage(
            span: DateInterval(start: hour.start, end: hour.end.addingTimeInterval(RecordingCoverageResolver.unknownAudioAllowance)),
            pages: pages(40, 41)))
        // Nothing known: no span, the ID's first page.
        #expect(found["dev:1:e1:50:0"] == RecordingCoverage(span: nil, pages: pages(50, 50)))
        #expect(found["not an id"] == nil)
        // No archive at all: every transcript is widened.
        let unindexed = RecordingCoverageResolver.coverage(of: ["dev:1:e1:10:0"], archive: nil, transcripts: transcripts)
        #expect(unindexed["dev:1:e1:10:0"]?.span?.end == later.end.addingTimeInterval(RecordingCoverageResolver.unknownAudioAllowance))
    }

    // MARK: Marks still being written (Codex round 3, D)

    /// A mark the owner has made counts before its write lands. It is dropped only once a read of the
    /// file shows it, or the owner turns the switch off: a read that started before the write (a tap
    /// during a reload) leaves it held, and so does a failed write.
    @Test func aHeldMarkLastsUntilTheFileHoldsItOrTheOwnerTurnsItOff() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let id = "dev:1:e1:0:0"
        let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]), pending: pending)
        let start = pending.generation
        pending.hold(PrivateMarkSet(recordings: [id], lastPages: [id: 3]), key: "r:" + id)
        #expect(pending.generation != start)
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // A reload that read the file before the write: the hold stays.
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isHeld(key: "r:" + id))
        // The write fails (here: it never happens). The hold stays, and the recording stays Private.
        #expect(await marks.privateRecordings(among: [id]) == [id])
        // A write with fewer pages than held does not settle it; the full write does.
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
        pending.hold(PrivateMarkSet(recordings: [id], lastPages: [id: 3]), key: "r:" + id)
        pending.settle(with: try library.loadPrivateMarks(), waiting: ["r:" + id])
        #expect(pending.isHeld(key: "r:" + id))
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        // The owner turns a held switch off: the hold goes at once.
        pending.hold(PrivateMarkSet(recordings: ["dev:1:e1:9:0"]), key: "r:dev:1:e1:9:0")
        pending.release(key: "r:dev:1:e1:9:0")
        #expect(await marks.privateRecordings(among: ["dev:1:e1:9:0"]).isEmpty)
        // Turning off a recording drops held marks on other IDs that cover its pages.
        pending.hold(PrivateMarkSet(recordings: ["dev:1:e1:16:0"], lastPages: ["dev:1:e1:16:0": 20]), key: "r:dev:1:e1:16:0")
        pending.releaseRecordings(overlapping: pages(10, 20))
        #expect(pending.isEmpty)
    }

    @Test func theStoredMarksTreatIDsNotInKeepersFormAsPrivate() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]))
        #expect(await marks.privateRecordings(among: ["dev:1:e1:0:0", "rec-A", "dev:1:e1:0:0 "]) == ["rec-A", "dev:1:e1:0:0 "])
    }

    @Test func anUnreadableMarksFileMakesEverythingPrivateAndIsKept() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "x:1:e1:0:0")
        let file = library.directory.appending(path: "private-marks.json")
        let bads = [
            #"{"schema": 1, "days": [], "days": [], "recordings": []}"#,
            #"{"schema": 4, "days": [], "recordings": []}"#,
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
            #"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:5:0", "lastPage": 4}]}"#,
            #"{"schema": 3, "days": [], "recordings": [{"id": "dev:1:e1:5:0"}, {"id": "dev:1:e1:5:0", "lastPage": 6}]}"#,
            #"{"schema": 3, "days": [], "recordings": ["dev:1:e1:5:0"]}"#,
        ]
        for bad in bads {
            try Data(bad.utf8).write(to: file)
            #expect(throws: (any Error).self, "\(bad)") { try library.loadPrivateMarks() }
            let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]))
            #expect(await marks.privateRecordings(among: ["a:1:e1:0:0", "b:1:e1:0:0"]) == ["a:1:e1:0:0", "b:1:e1:0:0"])
            // Never rewritten until fixed or removed.
            #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "y:1:e1:0:0") }
            #expect(try Data(contentsOf: file) == Data(bad.utf8))
        }
        // A good schema 3 file reads back exactly.
        let good = #"{"schema": 3, "days": [{"day": "2026-12-01", "timeZone": "UTC", "start": 817776000, "end": 817862400}], "recordings": [{"id": "dev:1:e1:5:0", "lastPage": 9}]}"#
        try Data(good.utf8).write(to: file)
        let read = try library.loadPrivateMarks()
        #expect(read.coveredIntervals == [day("2026-12-01", in: utc)])
        #expect(read.lastPages == ["dev:1:e1:5:0": 9])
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
        // A last page before the first is refused.
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "dev:1:e1:5:0", lastPage: 4) }
        #expect(try library.loadPrivateMarks().isEmpty)
        try library.setPrivate(true, recording: "dev-1:7:e1:3:42")
        #expect(try library.loadPrivateMarks().recordings == ["dev-1:7:e1:3:42"])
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
        let marks = StoredPrivacyMarks(library: library, coverage: FixedRecordingCoverage([:]))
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
