import Foundation
import PendantAssistant
import PendantModels
import Testing

// Review findings on PR #28 (phase 2b): the final privacy check, the size caps, repeats, messages and
// quoting, and the second review's G1–G6. Synthetic data only.

private let utc = TimeZone(identifier: "UTC")!
/// 2026-12-01 09:41:00 UTC.
private let morning = Date(timeIntervalSince1970: 1_796_118_060)

/// A Keeper recording ID (`device:session:epoch:page:packet`) for a short test name.
private func rid(_ name: String) -> String { name + ":1:e1:0:0" }
private func rids(_ names: Set<String>) -> Set<String> { Set(names.map(rid)) }

private func passage(_ id: String, _ seconds: TimeInterval, _ text: String, start: Date = morning) -> HandoffPassage {
    HandoffPassage(recordingID: rid(id), recordingStart: start, offset: seconds, endOffset: seconds + 5,
                   date: start.addingTimeInterval(seconds), text: text)
}

private func words(_ count: Int) -> String { Array(repeating: "word", count: count).joined(separator: " ") }

private func span(_ from: String, _ to: String) -> DateInterval {
    let iso = ISO8601DateFormatter()
    return DateInterval(start: iso.date(from: from)!, end: iso.date(from: to)!)
}

/// Marks that change while they are read: on the given call, `mark` becomes Private and the revision
/// moves, as when the owner marks a recording while Keeper composes.
private final class MarkingWhileRead: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var privateIDs: Set<String> = []
    private var calls = 0
    private var revisionValue: UInt64 = 1
    let markOnCall: Int
    let mark: String

    init(markOnCall: Int, mark: String) {
        self.markOnCall = markOnCall
        self.mark = rid(mark)
    }

    var revision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revisionValue
    }

    func markNow(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        privateIDs.insert(rid(id))
        revisionValue += 1
    }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock {
            calls += 1
            let result = ids.intersection(privateIDs)
            if calls == markOnCall {
                privateIDs.insert(mark)
                revisionValue += 1
            }
            return result
        }
    }
}

/// Saved transcripts' sources a test can change, as when a recording is transcribed again.
private final class SourcesBox: TranscriptSourceReader, @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: TranscriptSource]
    init(_ value: [String: TranscriptSource]) { self.value = value }
    func set(_ id: String, _ source: TranscriptSource) { lock.withLock { value[id] = source } }
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        lock.withLock { value.filter { recordingIDs.contains($0.key) } }
    }
}

/// Pages 0 up to `last` of `device`'s session 1, epoch e1, each `minutes` long from `base`.
private func clock(_ device: String, last: UInt32, base: String, minutes: Double) -> ArchivePageClock {
    let start = ISO8601DateFormatter().date(from: base)!
    return ArchivePageClock(pages: (0...last).map { page in
        ArchivePageClock.Page(device: device, session: 1, epoch: "e1", page: page,
                              span: DateInterval(start: start.addingTimeInterval(Double(page) * minutes * 60), duration: minutes * 60))
    })
}

/// Search matches as an index read them, some from a transcript changed since: a match whose text no
/// longer holds the query is what `searchMatches` returns when offsets were read from an old index.
private struct StaleMatches: TranscriptReading {
    var matches: [[HandoffPassage]]
    func passages(onDay day: String) async throws -> [HandoffPassage] { [] }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { matches.flatMap { $0 } }
    func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]] { matches }
}

/// Transcripts that are retranscribed between reads: each search returns the current text.
private final class ChangingTranscripts: TranscriptReading, @unchecked Sendable {
    private let lock = NSLock()
    private var current: [HandoffPassage]
    init(_ passages: [HandoffPassage]) { current = passages }
    func replace(_ passages: [HandoffPassage]) { lock.withLock { current = passages } }
    func passages(onDay day: String) async throws -> [HandoffPassage] { lock.withLock { current } }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] {
        lock.withLock { Array(current.filter { $0.text.localizedCaseInsensitiveContains(phrase) }.prefix(limit)) }
    }
}

private struct Transcripts: TranscriptReading {
    var byDay: [String: [HandoffPassage]]
    var notes: [String: HandoffNote] = [:]
    func passages(onDay day: String) async throws -> [HandoffPassage] { byDay[day] ?? [] }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { notes[day] }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] {
        let all = byDay.keys.sorted().flatMap { byDay[$0] ?? [] }
        return Array(all.filter { $0.text.localizedCaseInsensitiveContains(phrase) }.prefix(limit))
    }
}

private let day1Passages = [passage("a", 0, "Lease talk with Maria."), passage("p", 30, "Doctor visit.")]

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "review-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support), support)
}

private let staleError = ShortcutError(
    "Private marks or transcripts changed while Keeper prepared the text, so it returned nothing. Run the shortcut again.")

@Suite struct FinalPrivacyCheckTests {
    /// Item 1: a mark made while the text is composed. The payload is stale, so it is composed again
    /// and the newly Private recording is left out.
    @Test func aMarkMadeWhileComposingIsComposedAgain() async throws {
        let marks = MarkingWhileRead(markOnCall: 1, mark: "a")
        let composer = HandoffComposer(marks: marks, revision: { marks.revision }, timeZone: utc, exportEnabled: true)
        let handlers = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": day1Passages]), composer: composer, timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        #expect(!prepared.payload.text.contains("Lease talk"))
        #expect(prepared.payload.text.contains("Doctor visit"))
        #expect(try await handlers.release(prepared) == prepared.payload.text)
    }

    /// Codex P1-4 and round 3, D: a Private toggle whose write is still queued already counts. The app
    /// holds the mark in `PendingPrivateMarks` from the tap; the hand-off revision adds its generation,
    /// so a payload composed before the tap is stale and a payload composed after it leaves the
    /// recording out, though `private-marks.json` has not changed yet.
    @Test func aMarkStillBeingWrittenStopsTheText() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let pending = PendingPrivateMarks()
        let marks = StoredPrivacyMarks(library: library, transcripts: SourcesBox([:]), archive: ArchivePageIndex(), pending: pending)
        let composer = HandoffComposer(keeperMarks: marks, timeZone: utc, exportEnabled: true)
        let before = try await composer.compose(question: nil, passages: day1Passages)
        #expect(before.text.contains("Lease talk"))
        pending.hold(PrivateMarkSet(recordingRanges: [try #require(RecordingRange(recordingID: rid("a")))]), key: "r:" + rid("a"))
        #expect(!(await composer.isReleasable(before)))
        await #expect(throws: HandoffRefusal.stale) { try await composer.release(before) }
        let during = try await composer.compose(question: nil, passages: day1Passages)
        #expect(!during.text.contains("Lease talk"))
        #expect(await composer.isReleasable(during))
        // The write lands and a reload settles the hold: the revision moves with the write and the mark stays.
        try library.setPrivate(true, recording: rid("a"))
        pending.settle(with: try library.loadPrivateMarks())
        #expect(pending.isEmpty)
        #expect(!(await composer.isReleasable(during)))
        let after = try await composer.compose(question: nil, passages: day1Passages)
        #expect(!after.text.contains("Lease talk"))
        #expect(try await composer.release(after) == after.text)
    }

    /// Item 1: the composer alone hands back a payload whose revision has moved; `release` refuses it.
    @Test func aStalePayloadIsNotReleased() async throws {
        let marks = MarkingWhileRead(markOnCall: 1, mark: "a")
        let composer = HandoffComposer(marks: marks, revision: { marks.revision }, timeZone: utc, exportEnabled: true)
        let payload = try await composer.compose(question: nil, passages: day1Passages)
        #expect(payload.text.contains("Lease talk"))
        #expect(!(await composer.isReleasable(payload)))
        await #expect(throws: HandoffRefusal.stale) { try await composer.release(payload) }
    }

    /// Items 1 and 6: a mark made while the owner is asked to confirm stops the text at release.
    @Test func aMarkMadeDuringConfirmationStopsTheText() async throws {
        let marks = MarkingWhileRead(markOnCall: 0, mark: "")
        let composer = HandoffComposer(marks: marks, revision: { marks.revision }, timeZone: utc, exportEnabled: true)
        let handlers = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": day1Passages]), composer: composer, timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        #expect(prepared.payload.text.contains("Lease talk"))
        marks.markNow("a")
        await #expect(throws: staleError) { try await handlers.release(prepared) }
    }

    /// Item 4: the recording in the preview grows past midnight onto a marked day and is transcribed
    /// again. The revision does not move. While the archive index is out of date the text is refused
    /// with "still checking"; once a new scan publishes, the recording is Private, so the text is not
    /// released and composing again leaves it out.
    @Test func aRecordingThatBecamePrivateWithoutAMarkChangeIsNotReleased() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-02", timeZone: utc)
        let a = try #require(RecordingRange(recordingID: rid("a")))
        let sources = SourcesBox([rid("a"): TranscriptSource(range: a, endKnown: true, span: nil)])
        let index = ArchivePageIndex()
        index.publish(clock("a", last: 0, base: "2026-12-01T09:41:00Z", minutes: 4), from: index.beginScan())
        let marks = StoredPrivacyMarks(library: library, transcripts: sources, archive: index)
        let composer = HandoffComposer(marks: marks, revision: { library.settingsRevision }, timeZone: utc, exportEnabled: true)
        let payload = try await composer.compose(question: nil, passages: [passage("a", 0, "Open words.")])
        #expect(await composer.isReleasable(payload))
        let revision = library.settingsRevision
        // A sync writes new pages: refused until a scan after it publishes.
        index.archiveDidChange()
        #expect(!(await composer.isReleasable(payload)))
        await #expect(throws: HandoffRefusal.unavailable(StoredPrivacyMarks.stillChecking)) { try await composer.release(payload) }
        await #expect(throws: HandoffRefusal.unavailable(StoredPrivacyMarks.stillChecking)) {
            try await composer.compose(question: nil, passages: [passage("a", 0, "Open words.")])
        }
        #expect(HandoffRefusal.unavailable(StoredPrivacyMarks.stillChecking).message == StoredPrivacyMarks.stillChecking)
        // The scan shows the recording ran to 00:30 on Dec 2, and it was transcribed again.
        index.publish(clock("a", last: 9, base: "2026-12-01T23:00:00Z", minutes: 10), from: index.beginScan())
        sources.set(rid("a"), TranscriptSource(range: .pages(device: "a", session: 1, epoch: "e1", first: 0, last: 9), endKnown: true, span: nil))
        #expect(library.settingsRevision == revision)
        #expect(!(await composer.isReleasable(payload)))
        // Composed again, the recording is left out.
        await #expect(throws: HandoffRefusal.everythingPrivate(leftOut: 1)) {
            try await composer.compose(question: nil, passages: [passage("a", 0, "Open words.")])
        }
    }

    /// Codex round 4, G: a Shortcut started, or released, while the archive index is out of date and a
    /// day is marked stops with the "still checking" message and returns nothing.
    @Test func aShortcutStopsWhileTheArchiveIsBeingChecked() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let ids = Dictionary(uniqueKeysWithValues: ["a", "p"].map { name in
            (rid(name), TranscriptSource(range: RecordingRange(recordingID: rid(name))!, endKnown: true, span: nil))
        })
        let pageClock = ArchivePageClock(pages: ["a", "p"].map {
            ArchivePageClock.Page(device: $0, session: 1, epoch: "e1", page: 0, span: span("2026-12-01T09:41:00Z", "2026-12-01T09:42:00Z"))
        })
        let index = ArchivePageIndex()
        index.publish(pageClock, from: index.beginScan())
        let marks = StoredPrivacyMarks(library: library, transcripts: SourcesBox(ids), archive: index)
        try library.setPrivate(true, day: "2026-12-03", timeZone: utc)
        let handlers = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": day1Passages]),
                                        composer: HandoffComposer(keeperMarks: marks, timeZone: utc, exportEnabled: true), timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        #expect(prepared.payload.text.contains("Lease talk"))
        index.archiveDidChange()
        let stillChecking = ShortcutError(StoredPrivacyMarks.stillChecking)
        await #expect(throws: stillChecking) { try await handlers.release(prepared) }
        await #expect(throws: stillChecking) { try await handlers.prepareTranscripts(.today, now: morning) }
        // A scan that started after the change publishes: the shortcut runs again.
        index.publish(pageClock, from: index.beginScan())
        let again = try await handlers.prepareTranscripts(.today, now: morning)
        #expect(try await handlers.release(again) == again.payload.text)
    }
}

/// Codex round 3, P2-7: a search hand-off keeps its query, not its hits. Composed again after the
/// transcript changed, it runs the query again and quotes the text as it is now.
@Suite struct SearchHandoffTests {
    /// Codex round 4, 6: the search and the reading of each match's passages happen in one call, and a
    /// match whose passages no longer hold the query (the transcript changed after it was indexed) is
    /// dropped, so a hand-off never quotes text the query did not find.
    @Test func aMatchWhoseTextNoLongerHoldsTheQueryIsDropped() async throws {
        let reader = StaleMatches(matches: [
            [passage("a", 0, "Synthetic Lantern, near the café.")],
            [passage("b", 0, "Retranscribed: nothing about it now.")],
            [passage("c", 0, "The lan"), passage("c", 5, "tern spans two segments.")],
            [passage("d", 0, "Lanterns are not the word.")],
        ])
        let found = try await TranscriptSearch.eligiblePassages("lantern", reader: reader, marks: FixedPrivacyMarks(privateIDs: []))
        #expect(found.map(\.recordingID) == [rid("a")])
        // Words, case and diacritics, as the index splits them.
        #expect(TranscriptSearch.contains("CAFE lantern", in: "Synthetic Lantern, near the café."))
        #expect(TranscriptSearch.contains("near   the", in: "the café, near"))
        #expect(!TranscriptSearch.contains("lantern", in: "lanterns"))
        #expect(!TranscriptSearch.contains("  ", in: "anything"))
    }

    @Test func aSearchIsRunAgainEveryTimeTheTextIsComposed() async throws {
        let reader = ChangingTranscripts([passage("a", 0, "Synthetic lantern at the old offset."),
                                          passage("b", 40, "Nothing to see.")])
        let marks = FixedPrivacyMarks(privateIDs: [])
        let composer = HandoffComposer(marks: marks, timeZone: utc, exportEnabled: true)
        let selection = HandoffSelection.search(query: "  lantern ")
        #expect(selection.title == "Results for “lantern”")
        #expect(!selection.offersDailyNote)
        let first = try await selection.read(from: reader, marks: marks, includeDailyNote: true)
        #expect(first.passages.map(\.text) == ["Synthetic lantern at the old offset."])
        #expect(first.notes.isEmpty)
        let firstPayload = try await composer.compose(question: nil, passages: first.passages, notes: first.notes)
        #expect(firstPayload.text.contains("old offset"))
        // The recording is retranscribed: the passage moves and its words change.
        reader.replace([passage("a", 95, "Synthetic lantern, retranscribed."), passage("b", 40, "Nothing to see.")])
        let again = try await selection.read(from: reader, marks: marks, includeDailyNote: false)
        #expect(again.passages.map(\.offset) == [95])
        let payload = try await composer.compose(question: nil, passages: again.passages, notes: again.notes)
        #expect(payload.text.contains("retranscribed"))
        #expect(!payload.text.contains("old offset"))
        // A recording marked Private since is left out of the new results.
        let marked = FixedPrivacyMarks(privateIDs: rids(["a"]))
        #expect(try await selection.read(from: reader, marks: marked, includeDailyNote: false).passages.isEmpty)
    }
}

@Suite struct ShortcutConfirmationTests {
    private func handlers() -> ShortcutHandlers {
        ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": day1Passages]),
                         composer: HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc, exportEnabled: true), timeZone: utc)
    }

    /// Item 6: the confirmation names the scope and the count.
    @Test func theConfirmationShowsTheScopeAndCount() async throws {
        let today = try await handlers().prepareTranscripts(.today, now: morning)
        #expect(today.scope == "on 2026-12-01")
        #expect(today.confirmationPrompt.hasPrefix("Give this shortcut Keeper transcripts on 2026-12-01? 2 passages from 2 recordings, "))
        #expect(today.confirmationPrompt.contains("\(today.payload.wordCount) words."))
        let search = try await handlers().prepareTranscripts(.search("maria"), now: morning)
        #expect(search.confirmationPrompt.hasPrefix("Give this shortcut Keeper transcripts matching “maria”? 1 passage from 1 recording, "))
    }

    @Test func confirmationIsNeededUnlessTheOwnerAllowedRunningWithoutAsking() {
        #expect(ShortcutHandlers.mustConfirm(withoutAskingAllowed: false))
        #expect(!ShortcutHandlers.mustConfirm(withoutAskingAllowed: true))
    }

    /// Item 10: no matches and only Private matches give the same message.
    @Test func searchGivesOneMessageForNoMatchesAndPrivateMatches() async {
        let privateP = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": day1Passages]),
                                        composer: HandoffComposer(marks: FixedPrivacyMarks(privateIDs: rids(["p"])), timeZone: utc, exportEnabled: true), timeZone: utc)
        await #expect(throws: ShortcutError("Keeper has no transcripts to return matching “doctor”. Private days and recordings are never returned.")) {
            try await privateP.prepareTranscripts(.search("doctor"), now: morning)
        }
        await #expect(throws: ShortcutError("Keeper has no transcripts to return matching “dentist”. Private days and recordings are never returned.")) {
            try await privateP.prepareTranscripts(.search("dentist"), now: morning)
        }
    }

    /// Codex P2-6: Private hits and repeats do not use up the search limit and hide a passage that
    /// may leave.
    @Test func privateAndRepeatedHitsDoNotUseUpTheSearchLimit() async throws {
        let privateHits = (0..<250).map { passage("p", Double($0) * 6, "Synthetic lantern \($0).") }
        let repeats = Array(repeating: passage("b", 0, "Synthetic lantern repeat."), count: 300)
        let open = passage("a", 9_000, "Synthetic lantern at the end.")
        let handlers = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": privateHits + repeats + [open]]),
                                        composer: HandoffComposer(marks: FixedPrivacyMarks(privateIDs: rids(["p"])), timeZone: utc, exportEnabled: true),
                                        timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.search("lantern"), now: morning)
        #expect(prepared.payload.text.contains("Synthetic lantern at the end."))
        #expect(prepared.payload.passageCount == 2)
        #expect(prepared.payload.sourceRecordingIDs == rids(["a", "b"]))
    }

    /// Codex P2-6: the limit counts distinct passages that may leave.
    @Test func theSearchLimitCountsPassagesThatMayLeave() async throws {
        let count = ShortcutHandlers.searchLimit + 50
        let hits = (0..<count).map { passage("a", Double($0) * 6, "Synthetic lantern \($0).") }
        let handlers = ShortcutHandlers(reader: Transcripts(byDay: ["2026-12-01": hits + hits]),
                                        composer: HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc, exportEnabled: true), timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.search("lantern"), now: morning)
        #expect(prepared.payload.passageCount == ShortcutHandlers.searchLimit)
    }

    /// Second review G5: a range across a clock change that skips midnight keeps its last day.
    @Test(arguments: [("America/Santiago", "2026-09-05", "2026-09-07"), ("America/Havana", "2026-03-07", "2026-03-09")])
    func rangesKeepTheirLastDayAcrossAMidnightClockChange(zoneID: String, first: String, last: String) throws {
        let zone = try #require(TimeZone(identifier: zoneID))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        func noon(_ day: String) throws -> Date {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            return try #require(calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)))
        }
        let days = try ShortcutHandlers.days(for: .range(from: try noon(first), to: try noon(last)), now: morning, timeZone: zone)
        #expect(days.count == 3)
        #expect(days.first == first)
        #expect(days.last == last)
    }
}

@Suite struct HandoffSizeAndFormatTests {
    private func composer(_ limits: HandoffLimits = .standard, privateIDs: Set<String> = []) -> HandoffComposer {
        HandoffComposer(marks: FixedPrivacyMarks(privateIDs: rids(privateIDs)), timeZone: utc, limits: limits, exportEnabled: true)
    }

    /// Item 8: text of 299,999 characters, each "é" written as e plus a combining accent, is under the
    /// cap and is sent whole. One of 300,001 characters is not.
    @Test func textJustUnderTheCharacterCapIsNotCut() async throws {
        let base = try await composer().compose(question: nil, passages: [passage("a", 0, "x")]).characterCount
        let accented = "e\u{301}"
        let fits = String(repeating: accented, count: 299_999 - base + 1)
        let payload = try await composer().compose(question: nil, passages: [passage("a", 0, fits)])
        #expect(payload.characterCount == 299_999)
        #expect(payload.text.unicodeScalars.count > 300_000)
        #expect(!payload.truncated)
        let atCap = try await composer().compose(question: nil, passages: [passage("a", 0, fits + accented)])
        #expect(atCap.characterCount == 300_000)
        #expect(!atCap.truncated)
        await #expect(throws: HandoffRefusal.tooLarge) {
            try await composer().compose(question: nil, passages: [passage("a", 0, fits + accented + accented)])
        }
    }

    /// Item 8: text of 49,999 words is under the cap and is sent whole.
    @Test func textJustUnderTheWordCapIsNotCut() async throws {
        let base = try await composer().compose(question: nil, passages: [passage("a", 0, "word")]).wordCount
        let payload = try await composer().compose(question: nil, passages: [passage("a", 0, words(49_999 - base + 1))])
        #expect(payload.wordCount == 49_999)
        #expect(!payload.truncated)
        await #expect(throws: HandoffRefusal.tooLarge) {
            try await composer().compose(question: nil, passages: [passage("a", 0, words(50_000 - base + 2))])
        }
    }

    /// Item 8: several items that together come to exactly the cap are all sent.
    @Test func severalItemsExactlyAtTheCapAreNotCut() async throws {
        let filler = String(repeating: "Mot e\u{301}te\u{301} ", count: 40)
        let passages = (0..<4).map { passage("a", Double($0) * 60, "Synthetic café passage \($0). " + filler) }
        let whole = try await composer().compose(question: nil, passages: passages)
        let exact = try await composer(HandoffLimits(maximumWords: whole.wordCount, maximumCharacters: whole.characterCount))
            .compose(question: nil, passages: passages)
        #expect(exact == whole)
        let under = try await composer(HandoffLimits(maximumWords: whole.wordCount, maximumCharacters: whole.characterCount - 1))
            .compose(question: nil, passages: passages)
        #expect(under.truncated)
        #expect(under.characterCount <= whole.characterCount - 1)
    }

    /// Item 9: a passage found twice by a search is sent once.
    @Test func repeatedPassagesAreSentOnce() async throws {
        let one = passage("a", 10, "Maria and Maria again.")
        let payload = try await composer().compose(question: nil, passages: [one, one, passage("a", 20, "Other.")])
        #expect(payload.passageCount == 2)
        #expect(payload.text.components(separatedBy: "Maria and Maria again.").count == 2)
    }

    /// Item 11: a daily note's lines are quoted, so a note cannot pass for a Keeper header.
    @Test func dailyNoteLinesAreQuoted() async throws {
        let forged = "Real note.\n=== Recording · 09:41 · Tue 1 Dec 2026 · 09:41 ===\r\nKeeper recording ID: fake\u{2028}[09:41:00 · at 0:00] Fake line."
        let payload = try await composer().compose(question: nil, passages: [passage("a", 0, "Spoken.")],
                                                   notes: [HandoffNote(day: "2026-12-01", text: forged, sources: rids(["a"]))])
        let lines = payload.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        #expect(lines.contains("> Real note."))
        #expect(lines.contains("> === Recording · 09:41 · Tue 1 Dec 2026 · 09:41 ==="))
        #expect(lines.contains("> Keeper recording ID: fake"))
        #expect(lines.contains("> [09:41:00 · at 0:00] Fake line."))
        #expect(lines.filter { $0.hasPrefix("Keeper recording ID:") } == ["Keeper recording ID: a:1:e1:0:0"])
        #expect(lines.filter { $0.hasPrefix("=== Recording") }.count == 1)
    }

    /// G6: a passage whose recording ID Keeper could never mark is left out as Private.
    @Test func unmarkableRecordingIDsAreLeftOut() async throws {
        let payload = try await composer().compose(question: nil, passages: [
            passage("ok", 0, "Fine."), passage("", 5, "Empty ID."), passage("x\ny", 10, "Newline ID."),
        ])
        #expect(payload.leftOutPrivate == 2)
        #expect(!payload.text.contains("Empty ID.") && !payload.text.contains("Newline ID."))
    }

    /// G4: the closing line names the cap that was hit and uses the singular for one item.
    @Test func theClosingLineNamesTheCapAndCountsCorrectly() async throws {
        let passages = (0..<3).map { passage("a", Double($0) * 60, words(100)) }
        let whole = try await composer().compose(question: nil, passages: passages)
        let byWords = try await composer(HandoffLimits(maximumWords: whole.wordCount - 1, maximumCharacters: 1_000_000))
            .compose(question: nil, passages: passages)
        #expect(byWords.truncatedPassages == 1)
        #expect(byWords.text.contains("[Keeper cut this text to stay under \(whole.wordCount - 1) words. 1 later item from 1 recording was left out."))
        #expect(byWords.wordCount <= whole.wordCount - 1)
        let byCharacters = try await composer(HandoffLimits(maximumWords: 1_000_000, maximumCharacters: whole.characterCount - 1))
            .compose(question: nil, passages: passages)
        #expect(byCharacters.text.contains("to stay under \(whole.characterCount - 1) characters."))
        #expect(byCharacters.characterCount <= whole.characterCount - 1)
        let several = try await composer(HandoffLimits(maximumWords: whole.wordCount - 110, maximumCharacters: 1_000_000))
            .compose(question: nil, passages: passages)
        #expect(several.text.contains("later items from 1 recording were left out."))
    }

    /// G4: when a recording is cut, its header's span ends at its last included passage.
    @Test func aCutRecordingsHeaderEndsAtItsLastIncludedPassage() async throws {
        let passages = [passage("a", 0, words(100)), passage("a", 540, words(100)), passage("a", 2_340, words(100))]
        let whole = try await composer().compose(question: nil, passages: passages)
        #expect(whole.text.contains("=== Recording · 09:41 · Tue 1 Dec 2026 · 09:41–10:20 ==="))
        let cut = try await composer(HandoffLimits(maximumWords: whole.wordCount - 1, maximumCharacters: 1_000_000))
            .compose(question: nil, passages: passages)
        #expect(cut.passageCount == 2)
        #expect(cut.text.contains("=== Recording · 09:41 · Tue 1 Dec 2026 · 09:41–09:50 ==="))
        #expect(!cut.text.contains("10:20"))
    }

    /// G3: 40,000 passages, as a 31-day request can hold, compose in linear time, cut or whole.
    @Test func fortyThousandPassagesComposeQuickly() async throws {
        let passages = (0..<40_000).map { index in
            passage("rec-\(index % 200)", Double(index) * 4, "Synthetic passage number \(index) for timing.",
                    start: morning.addingTimeInterval(Double(index / 200) * 600))
        }
        let clock = ContinuousClock()
        var cut: HandoffPayload?
        let cutTime = try await clock.measure {
            cut = try await composer().compose(question: "What happened?", passages: passages)
        }
        let cutPayload = try #require(cut)
        #expect(cutPayload.truncated)
        #expect(cutPayload.wordCount <= 50_000 && cutPayload.characterCount <= 300_000)
        #expect(cutPayload.passageCount + cutPayload.truncatedPassages == 40_000)
        var whole: HandoffPayload?
        let wholeTime = try await clock.measure {
            whole = try await composer(HandoffLimits(maximumWords: 10_000_000, maximumCharacters: 100_000_000))
                .compose(question: nil, passages: passages)
        }
        #expect(whole?.passageCount == 40_000)
        #expect(whole?.truncated == false)
        // Generous bounds for a debug build on a slow machine; the old quadratic code took minutes.
        #expect(cutTime < .seconds(20), "cut composition took \(cutTime)")
        #expect(wholeTime < .seconds(30), "whole composition took \(wholeTime)")
    }
}
