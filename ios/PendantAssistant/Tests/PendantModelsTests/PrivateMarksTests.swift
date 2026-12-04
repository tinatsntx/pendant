import Foundation
import PendantModels
import Testing

private let chicago = TimeZone(identifier: "America/Chicago")!
private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

/// A time zone a test can change between checks.
private final class ZoneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var zone: TimeZone
    init(_ zone: TimeZone) { self.zone = zone }
    var value: TimeZone {
        get { lock.lock(); defer { lock.unlock() }; return zone }
        set { lock.lock(); defer { lock.unlock() }; zone = newValue }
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
        try first.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        try first.setPrivate(true, recording: "rec-A")
        let second = AssistantLibrary(support: support)
        #expect(try second.loadPrivateMarks() == PrivateMarkSet(dayMarks: [PrivateDayMark(day: "2026-12-01", timeZone: "America/Chicago")],
                                                                recordings: ["rec-A"]))
        // Marking the same day in another zone adds that zone; unmarking removes the day in every zone.
        try second.setPrivate(true, day: "2026-12-01", timeZone: losAngeles)
        #expect(try second.loadPrivateMarks().dayMarks.count == 2)
        try second.setPrivate(false, day: "2026-12-01")
        #expect(try first.loadPrivateMarks() == PrivateMarkSet(recordings: ["rec-A"]))
    }

    @Test func aMarkChangeBumpsTheSettingsRevision() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let start = library.settingsRevision
        try library.setPrivate(true, recording: "rec-A")
        let marked = library.settingsRevision
        #expect(marked > start)
        // Setting a mark that is already set changes nothing and leaves the revision.
        try library.setPrivate(true, recording: "rec-A")
        #expect(library.settingsRevision == marked)
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        #expect(library.settingsRevision > marked)
    }

    /// The outbound gate documents that its revision covers the marks: a decision taken before a mark
    /// change is no longer current after it.
    @Test func aMarkChangeInvalidatesAGateDecision() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let gate = OutboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] },
                                marks: StoredPrivacyMarks(library: library, recordingSpans: FixedRecordingSpans([:])),
                                revision: { library.settingsRevision })
        let spec = try #require(try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil).provider("cloud"))
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        let verdicts = await gate.verdicts(provider: spec, url: url,
                                           purpose: .feature(.ask, background: false, sources: .recordings(["rec-A"])))
        #expect(verdicts.foreground == nil)
        #expect(gate.isCurrent(verdicts))
        try library.setPrivate(true, recording: "rec-A")
        #expect(!gate.isCurrent(verdicts))
        let after = await gate.verdicts(provider: spec, url: url,
                                        purpose: .feature(.ask, background: false, sources: .recordings(["rec-A"])))
        #expect(after.foreground == .privateMaterial)
    }

    @Test func aRecordingIsPrivateThroughItsDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        let spans = FixedRecordingSpans([
            "a": span("2026-12-01T15:00:00Z", "2026-12-01T16:00:00Z"),
            "b": span("2026-12-02T15:00:00Z", "2026-12-02T16:00:00Z"),
            // Starts the evening before and runs into Dec 1 in Chicago.
            "c": span("2026-12-01T05:00:00Z", "2026-12-01T06:30:00Z"),
        ])
        let marks = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { chicago })
        // "unplaced" has no known span while a day is marked, so it counts as Private.
        #expect(await marks.privateRecordings(among: ["a", "b", "c", "unplaced"]) == ["a", "c", "unplaced"])
        try library.setPrivate(false, day: "2026-12-01")
        // With no day marked, a recording's span does not matter.
        #expect(await marks.privateRecordings(among: ["a", "b", "c", "unplaced"]).isEmpty)
    }

    /// Review item 2: one passage from 23:59:55 to 00:00:10 makes its recording Private when the
    /// second day is marked, though it starts on the first.
    @Test func aPassageAcrossMidnightIsPrivateThroughEitherDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        // 23:59:55 to 00:00:10 in Chicago, Dec 1 to Dec 2.
        let spans = FixedRecordingSpans(["night": span("2026-12-02T05:59:55Z", "2026-12-02T06:00:10Z")])
        let marks = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { chicago })
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night"]) == ["night"])
        try library.setPrivate(false, day: "2026-12-02")
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night"]) == ["night"])
        try library.setPrivate(false, day: "2026-12-01")
        try library.setPrivate(true, day: "2026-12-03", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["night"]).isEmpty)
    }

    /// Second review G1: a recording that starts at 23:55 with six minutes of silence, first words at
    /// 00:01, is Private when the day it started on is marked: its span starts at the recording's start.
    @Test func silenceBeforeMidnightStillCountsForThatDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let spans = FixedRecordingSpans(["quiet": span("2026-12-02T05:55:00Z", "2026-12-02T06:01:10Z")])
        let marks = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { chicago })
        try library.setPrivate(true, day: "2026-12-01", timeZone: chicago)
        #expect(await marks.privateRecordings(among: ["quiet"]) == ["quiet"])
    }

    /// Review item 3: a recording made at 00:15 on Dec 2 in Chicago is Dec 1 in Los Angeles. The day
    /// mark keeps its zone, so it still covers the recording after the iPhone moves.
    @Test func aDayMarkKeepsItsTimeZone() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        let spans = FixedRecordingSpans([
            "chicago-night": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"), // 00:15 Chicago, 22:15 Dec 1 LA
            "la-late": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z"),       // 23:30 Dec 2 LA, 01:30 Dec 3 Chicago
            "later": span("2026-12-03T12:00:00Z", "2026-12-03T12:10:00Z"),         // Dec 3 in both
        ])
        let inLA = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { losAngeles })
        // The Chicago day still covers its hours, and Dec 2 as Los Angeles shows it is covered too.
        #expect(await inLA.privateRecordings(among: ["chicago-night", "la-late", "later"]) == ["chicago-night", "la-late"])
        let inChicago = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { chicago })
        #expect(await inChicago.privateRecordings(among: ["chicago-night", "la-late", "later"]) == ["chicago-night"])
    }

    /// Second review G2: the zone is read at every check, never captured when the app started.
    @Test func theCurrentZoneIsReadAtEveryCheck() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", timeZone: chicago)
        let zone = ZoneBox(chicago)
        let spans = FixedRecordingSpans(["la-late": span("2026-12-03T07:30:00Z", "2026-12-03T07:40:00Z")])
        let marks = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { zone.value })
        #expect(await marks.privateRecordings(among: ["la-late"]).isEmpty)
        zone.value = losAngeles
        #expect(await marks.privateRecordings(among: ["la-late"]) == ["la-late"])
    }

    /// Review item 3: a schema 1 file has bare day names. They load with no zone and cover the date in
    /// every zone, from 14 hours before its UTC start to 14 hours after its UTC end. A later change
    /// writes schema 2 and keeps them without a zone.
    @Test func daysFromSchemaOneCoverEveryZone() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "seed")
        let file = library.directory.appending(path: "private-marks.json")
        try Data(#"{"schema": 1, "days": ["2026-12-02"], "recordings": []}"#.utf8).write(to: file)
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"]))
        let spans = FixedRecordingSpans([
            "chicago-night": span("2026-12-02T06:15:00Z", "2026-12-02T06:20:00Z"),
            "kiritimati-start": span("2026-12-01T10:00:00Z", "2026-12-01T10:05:00Z"), // Dec 2 00:00 at UTC+14
            "baker-end": span("2026-12-03T11:55:00Z", "2026-12-03T11:59:00Z"),        // Dec 2 23:55 at UTC-12
            "before": span("2026-12-01T09:00:00Z", "2026-12-01T09:59:00Z"),
            "after": span("2026-12-03T14:01:00Z", "2026-12-03T14:30:00Z"),
        ])
        let marks = StoredPrivacyMarks(library: library, recordingSpans: spans, timeZone: { losAngeles })
        #expect(await marks.privateRecordings(among: Set(spans.spans.keys)) == ["chicago-night", "kiritimati-start", "baker-end"])
        try library.setPrivate(true, recording: "r")
        let rewritten = try String(contentsOf: file, encoding: .utf8)
        #expect(rewritten.contains(#""schema" : 2"#))
        #expect(try library.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-02"], recordings: ["r"]))
    }

    @Test func aZoneThisIPhoneDoesNotKnowCoversEveryZone() throws {
        let mark = PrivateDayMark(day: "2026-12-02", timeZone: "Mars/Olympus_Mons")
        let utcDay = try #require(PrivateDayMark.interval(of: "2026-12-02", in: TimeZone(identifier: "UTC")!))
        #expect(mark.intervals(current: chicago) == [DateInterval(start: utcDay.start.addingTimeInterval(-14 * 3600),
                                                                  end: utcDay.end.addingTimeInterval(14 * 3600))])
    }

    @Test func anUnreadableMarksFileMakesEverythingPrivateAndIsKept() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "x")
        let file = library.directory.appending(path: "private-marks.json")
        let bads = [
            #"{"schema": 1, "days": [], "days": [], "recordings": []}"#,
            #"{"schema": 3, "days": [], "recordings": []}"#,
            "not json",
            // Review item 7: values the write API refuses are refused on reading too.
            #"{"schema": 1, "days": ["2026-12-01\n"], "recordings": []}"#,
            #"{"schema": 1, "days": ["2026-02-30"], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01 "}], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01", "timeZone": "America/Chicago\n"}], "recordings": []}"#,
            #"{"schema": 2, "days": [{"day": "2026-12-01", "timeZone": ""}], "recordings": []}"#,
            #"{"schema": 2, "days": [], "recordings": [""]}"#,
            #"{"schema": 2, "days": [], "recordings": ["a\nb"]}"#,
        ]
        for bad in bads {
            try Data(bad.utf8).write(to: file)
            #expect(throws: (any Error).self) { try library.loadPrivateMarks() }
            let marks = StoredPrivacyMarks(library: library, recordingSpans: FixedRecordingSpans([:]))
            #expect(await marks.privateRecordings(among: ["a", "b"]) == ["a", "b"])
            // Never rewritten until fixed or removed.
            #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "y") }
            #expect(try Data(contentsOf: file) == Data(bad.utf8))
        }
    }

    @Test func onlyRealDaysAndIDsCanBeMarked() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        for day in ["2026-1-01", "../x", "", "2026-12-01\n", "２０２６-12-01", "2026-02-30", "2026-13-01", "2026-12-00"] {
            #expect(throws: (any Error).self) { try library.setPrivate(true, day: day) }
        }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "a\nb") }
    }

    // MARK: The shared source check

    @Test func theSourceCheckLeavesOutPrivateAndUnknownSources() async {
        let items = [
            SourcedItem(sources: ["a"], value: 1),
            SourcedItem(sources: ["b"], value: 2),
            SourcedItem(sources: [], value: 3),          // unknown source: Private
            SourcedItem(sources: ["a", "c"], value: 4),  // derived from a Private recording
            SourcedItem(sources: ["c"], value: 5),
        ]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: ["b"]))
        #expect(result.allowed.map(\.value) == [1, 4, 5])
        #expect(result.leftOut == 2)
        #expect(result.privateRecordings == ["b"])
        #expect(result.allowedSources == ["a", "c"])
    }

    /// Second review G6: a source ID Keeper could never mark counts as Private.
    @Test func theSourceCheckTreatsUnmarkableIDsAsPrivate() async {
        let long = String(repeating: "x", count: 513)
        let items = [
            SourcedItem(sources: ["ok"], value: 1),
            SourcedItem(sources: [""], value: 2),
            SourcedItem(sources: ["a\nb"], value: 3),
            SourcedItem(sources: [long], value: 4),
            SourcedItem(sources: ["ok", "line\u{2028}break"], value: 5),
        ]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: []))
        #expect(result.allowed.map(\.value) == [1])
        #expect(result.leftOut == 4)
    }

    @Test func theSourceCheckReadsTheMarksAsTheyStandNow() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, recordingSpans: FixedRecordingSpans([:]))
        let items = [SourcedItem(sources: ["a"], value: "x")]
        #expect(await SourceCheck.filter(items, marks: marks).allowed.count == 1)
        try library.setPrivate(true, recording: "a")
        #expect(await SourceCheck.filter(items, marks: marks).allowed.isEmpty)
    }

    @Test func theGateViewOfItems() {
        #expect(SourceCheck.textSources(of: [SourcedItem<Int>]()) == .ownerTextOnly)
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a"], value: 1), SourcedItem(sources: ["b"], value: 2)]) == .recordings(["a", "b"]))
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a"], value: 1), SourcedItem(sources: [], value: 2)]) == .unknown)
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

    private func span(_ from: String, _ to: String) -> DateInterval {
        let iso = ISO8601DateFormatter()
        return DateInterval(start: iso.date(from: from)!, end: iso.date(from: to)!)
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
