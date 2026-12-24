import Foundation
import PendantModels
@testable import PendantTranscripts
import Testing

private struct FakeTranscriber: Transcriber {
    let segments: [TranscriptSegment]
    var waitForCancellation = false

    func transcribe(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionResult {
        progress(0.5)
        if waitForCancellation {
            try await Task.sleep(for: .seconds(30))
        }
        try Task.checkCancellation()
        progress(1)
        return .transcribed(Transcript(
            recordingID: recordingID, recordingStart: recordingStart,
            segments: segments, engine: .speechAnalyzer, localeIdentifier: "en_US"
        ))
    }
}

private func transcribeAndSave(
    with transcriber: some Transcriber,
    directory: URL,
    store: TranscriptStore,
    id: String,
    start: Date,
    progress: @escaping @Sendable (Double) -> Void = { _ in }
) async throws -> Transcript {
    let result = try await transcriber.transcribe(
        audioURL: directory.appending(path: "synthetic.wav"), recordingID: id,
        recordingStart: start, progress: progress
    )
    try Task.checkCancellation()
    guard case .transcribed(let transcript) = result else {
        throw TestFailure.unexpectedUnavailable
    }
    try await store.save(transcript)
    return transcript
}

private enum TestFailure: Error { case unexpectedUnavailable }

func temporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Test func undatedTranscriptsRemainLocalByIDButLeaveTodayAndConversationDays() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let speech = FakeTranscriber(segments: [.init(startOffset: 0, endOffset: 1, text: "Synthetic words")])
    let epoch = Date(timeIntervalSince1970: 1)
    do {
        let legacy = try TranscriptStore(directory: directory, timeZone: .gmt)
        _ = try await transcribeAndSave(with: speech, directory: directory, store: legacy, id: "old", start: epoch)
        #expect(try await legacy.daysNeedingSummary() == ["1970-01-01"])
    }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt,
                                    hasCalendarDate: { $0.recordingID == "known" })
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try await store.daySnapshot("1970-01-01").day.passages.isEmpty)
    #expect(try await store.transcript(for: "old") != nil)
    let today = Date(timeIntervalSince1970: 1_700_000_000)
    for id in ["known", "withheld"] {
        _ = try await transcribeAndSave(with: speech, directory: directory, store: store, id: id, start: today)
    }
    let day = try await store.daySnapshot("2023-11-14")
    #expect(day.day.passages.map(\.recordingID) == ["known"])
    #expect(try await store.transcript(for: "withheld") != nil)
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Where a recording's words can be read, by recording ID.
private struct Found: Equatable {
    var search: [String], day: [String], passages: Set<String>
    init(_ store: TranscriptStore) async throws {
        search = try await store.search("Synthetic phrase").map(\.recordingID).sorted()
        day = try await store.transcriptDay("2023-11-14").passages.map(\.recordingID).sorted()
        passages = try await store.passageRecordingIDs()
    }
    init(_ ids: [String]) { (search, day, passages) = (ids, ids, Set(ids)) }
}

/// The same audio transcribed under two Bluetooth IDs. Once the second copy is hidden, its words leave search, days,
/// passages and the daily Markdown at once, and stay out after a save, a rebuild and a relaunch. Its JSON stays.
@Test(arguments: [false, true]) func wordsFromAHiddenCopyLeaveEveryIndexButTheirFileStays(interrupted: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let shown = "old:1:e1:1:0", hidden = "new:1:e1:1:0", other = "new:1:e1:7:0"
    let source = RecordingRevision(start: start, duration: 5, revision: "1:2:2")
    let filtering = Flag()
    func open() throws -> TranscriptStore {
        try TranscriptStore(directory: directory, timeZone: .gmt, isHiddenCopy: { id, revision in
            filtering.isSet && id == hidden && (revision == nil || revision?.revision == "1:2:2")
        })
    }
    let store = try open()
    for id in [shown, hidden, other] {
        try await store.save(words(id, "Synthetic phrase", at: start), sourceRevision: source, wallClockAt: nil)
    }
    let all = [hidden, other, shown]
    #expect(try await Found(store) == Found(all))
    #expect(try await store.removeHiddenCopies() == 0, "nothing is hidden yet, so nothing changes")
    let markdown = directory.appending(path: "transcripts/2023-11-14.md")
    func lines() throws -> Int { try String(contentsOf: markdown, encoding: .utf8).components(separatedBy: "Synthetic phrase").count - 1 }
    #expect(try lines() == 3)
    let before = try await store.transcriptDay("2023-11-14").fingerprint

    filtering.set()
    if interrupted {
        // Stopped partway, nothing is lost, and the next read finishes the job.
        await store.setCheckpoint { if $0 == "hidden.index.commit" { throw CocoaError(.fileWriteUnknown) } }
        await #expect(throws: CocoaError.self) { try await store.removeHiddenCopies() }
        await store.setCheckpoint { _ in }
    } else {
        #expect(try await store.removeHiddenCopies() == 1)
    }
    #expect(try await store.removeHiddenCopies() == 0)
    let kept = [other, shown]
    #expect(try await Found(store) == Found(kept))
    #expect(try lines() == 2)
    #expect(try await store.transcriptDay("2023-11-14").fingerprint != before, "notes, cards and to-dos are made again")
    #expect(try await store.transcript(for: hidden) != nil)
    // A transcription that finishes late is saved and stays out of sight.
    try await store.save(words(hidden, "Synthetic phrase", at: start), sourceRevision: source, wallClockAt: nil)
    #expect(try await Found(store) == Found(kept))
    try await store.rebuild()
    #expect(try await Found(store) == Found(kept))
    #expect(try await store.carriedOverRecordings().isEmpty)
    let reopened = try open()
    #expect(try await Found(reopened) == Found(kept))
    #expect(try await reopened.transcript(for: hidden) != nil)
}

@Test func backfillRebuildsLegacyDayAndPassageProjectionsOnRelaunch() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let id = "dev:1:e1:1:0"
    do {
        let prior = try TranscriptStore(directory: directory, timeZone: .gmt, hasCalendarDate: { _ in false })
        try await prior.save(words(id, "Synthetic phrase", at: start),
                             sourceRevision: RecordingRevision(start: start, duration: 5, revision: "1:2:2"), wallClockAt: nil)
        // The scan vetoed a missing page and a page with a hash mismatch.
        try await prior.save(words("dev:1:e1:3:0", "Damaged source", at: start),
                             sourceRevision: RecordingRevision(start: start, duration: 5, revision: "3:4:2"), wallClockAt: nil)
        #expect(try await prior.daysNeedingSummary().isEmpty)
    }
    // The previous build projected the library before legacy receipts existed.
    try Data(("7 " + TimeZone.gmt.identifier).utf8).write(to: directory.appending(path: ".transcript-projections"))
    for _ in 0..<2 {
        let store = try TranscriptStore(directory: directory, timeZone: .gmt, hasCalendarDate: { transcript in
            TranscriptSource.hasCalendarDate(recordingID: transcript.recordingID,
                                             revision: transcript.sourceRevision?.revision) { _, page in
                page == 1 || page == 2
            }
        })
        #expect(try await store.daysNeedingSummary() == ["2023-11-14"])
        let day = try await store.daySnapshot("2023-11-14")
        #expect(day.day.passages.map(\.date) == [start])
        #expect(day.day.passages.map(\.recordingID) == [id])
        #expect(try await store.transcript(for: "dev:1:e1:3:0") != nil)
        let passages = try await store.passages(ofRecording: id, ordinals: 0...1)
        #expect(passages.passages.map(\.date) == [start])
        let markdown = try String(contentsOf: directory.appending(path: "transcripts/2023-11-14.md"), encoding: .utf8)
        #expect(markdown.contains("Synthetic phrase"))
    }
}

@Test func aFutureSecondPageKeepsLegacyWordsOutOfDailyProjections() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let id = "dev:1:e1:1:0"
    let export = directory.appending(path: "transcripts/2023-11-14.md")
    do {
        let legacy = try TranscriptStore(directory: directory, timeZone: .gmt)
        try await legacy.save(words(id, "Synthetic phrase", at: start),
                              sourceRevision: RecordingRevision(start: start, duration: 3, revision: "1:2:2"), wallClockAt: nil)
        #expect(try await legacy.daysNeedingSummary() == ["2023-11-14"])
        #expect(FileManager.default.fileExists(atPath: export.path))
        #expect(try await legacy.passages(ofRecording: id, ordinals: 0...1).passages.count == 1)
    }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt, hasCalendarDate: { transcript in
        TranscriptSource.hasCalendarDate(recordingID: transcript.recordingID,
                                         revision: transcript.sourceRevision?.revision) { _, index in
            let date = index == 1 ? start : start.addingTimeInterval(48 * 3600 + 1)
            return date <= start.addingTimeInterval(48 * 3600)
        }
    })
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try await store.daySnapshot("2023-11-14").day.passages.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: export.path))
    #expect(try await store.passages(ofRecording: id, ordinals: 0...1).passages.isEmpty)
    #expect(try await store.transcript(for: id) != nil)
}

@Test func jsonMarkdownAndFTSPhraseSearch() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let day = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let later = try await transcribeAndSave(
        with: FakeTranscriber(segments: [.init(startOffset: 4, endOffset: 5, text: "Later recording.")]),
        directory: directory, store: store, id: "second", start: day.addingTimeInterval(60)
    )
    let earlier = try await transcribeAndSave(
        with: FakeTranscriber(segments: [
            .init(startOffset: 0, endOffset: 2, text: "Crème brûlée ☀️"),
            .init(startOffset: 14.25, endOffset: 16, text: "A synthetic", confidence: 0.91),
            .init(startOffset: 16.1, endOffset: 18, text: "lantern shines here."),
            .init(startOffset: 28, endOffset: 30, text: "Another synthetic lantern.")
        ]),
        directory: directory, store: store, id: "../résumé/💡", start: day
    )
    let jsonFiles = try FileManager.default.contentsOfDirectory(
        at: directory.appending(path: "recordings"), includingPropertiesForKeys: nil
    )
    #expect(jsonFiles.count == 2)
    #expect(await (try store.transcript(for: earlier.recordingID)) == earlier)
    #expect(await (try store.transcript(for: later.recordingID)) == later)
    #expect(await (try store.transcript(for: "missing")) == nil)

    let markdown = directory.appending(path: "transcripts/2026-12-01.md")
    let document = try String(contentsOf: markdown, encoding: .utf8)
    #expect(document == """
        # 2026-12-01

        **12:00:00** Crème brûlée ☀️

        **12:00:14** A synthetic

        **12:00:16** lantern shines here.

        **12:00:28** Another synthetic lantern.

        **12:01:04** Later recording.

        """)
    let hits = try await store.search("\"Synthetic lantern\"")
    #expect(hits.map(\.recordingID) == [earlier.recordingID, earlier.recordingID])
    let first = try #require(hits.first)
    #expect(abs(first.offsetSeconds - 14.25) <= 2)
    #expect(first.snippet.contains("synthetic lantern"))
    #expect(hits.last?.offsetSeconds == 28)
    // Codex P2-6: the first match runs from "A synthetic" into "lantern shines here."; the hit keeps
    // both segments, so a hand-off quotes the whole match.
    #expect(first.endOffsetSeconds == 16.1)
    #expect(earlier.segments(for: first).map(\.text) == ["A synthetic", "lantern shines here."])
    #expect(hits.last?.endOffsetSeconds == 28)
    #expect(try #require(hits.last).recordingID == earlier.recordingID)
    #expect(earlier.segments(for: try #require(hits.last)).map(\.text) == ["Another synthetic lantern."])
    #expect(try await store.search("creme brulee").count == 1)
    #expect(try await store.search("synthetic OR later").isEmpty)
    #expect(try await store.search("%%").isEmpty)
    #expect(try await store.search("lantern", limit: 1).count == 1)
}

@Test func replacementAndRebuildRegenerateAffectedDays() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T23:59:59Z"))
    let oldDay = directory.appending(path: "transcripts/2026-12-01.md")
    let newDay = directory.appending(path: "transcripts/2026-12-02.md")

    _ = try await transcribeAndSave(
        with: FakeTranscriber(segments: [
            .init(startOffset: 0, endOffset: 1, text: "Obsolete phrase."),
            .init(startOffset: 2, endOffset: 3, text: "Over midnight.")
        ]),
        directory: directory, store: store, id: "same", start: start
    )
    #expect(try String(contentsOf: oldDay, encoding: .utf8).contains("**23:59:59** Obsolete"))
    #expect(try String(contentsOf: newDay, encoding: .utf8).contains("**00:00:01** Over midnight."))
    _ = try await transcribeAndSave(
        with: FakeTranscriber(segments: [.init(startOffset: 3, endOffset: 4, text: "Replacement phrase.")]),
        directory: directory, store: store, id: "same", start: start
    )
    #expect(!FileManager.default.fileExists(atPath: oldDay.path))
    #expect(try await store.search("obsolete").isEmpty)

    // Simulate an interrupted projection write after the authoritative JSON was committed.
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    try FileManager.default.removeItem(at: newDay)
    try "partial index".write(
        to: directory.appending(path: "transcript-search.sqlite3"), atomically: true, encoding: .utf8
    )
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    let repaired = try await reopened.search("replacement phrase")
    #expect(repaired.count == 1)
    #expect(repaired.first?.offsetSeconds == 3)
    #expect(try String(contentsOf: newDay, encoding: .utf8).contains("Replacement phrase."))
    try await reopened.rebuild()
    #expect(try await reopened.search("replacement phrase") == repaired)
}

@Test func cancellationDoesNotSaveAPartialTranscript() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory)
    let (started, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let task = Task {
        try await transcribeAndSave(
            with: FakeTranscriber(segments: [.init(startOffset: 0, endOffset: 1, text: "Synthetic.")],
                                  waitForCancellation: true),
            directory: directory, store: store, id: "cancelled", start: Date()
        ) { _ in signal.yield(()) }
    }
    var iterator = started.makeAsyncIterator()
    _ = await iterator.next()
    task.cancel()
    signal.finish()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try await store.transcript(for: "cancelled") == nil)
    #expect(try await store.search("synthetic").isEmpty)
}

@Test func wallClockGapCrossesMidnightAndSurvivesReopenAndRebuild() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T23:58:00Z"))
    let transcript = Transcript(recordingID: "gap", recordingStart: start, segments: [
        .init(startOffset: 2, endOffset: 3, text: "Before silence."),
        .init(startOffset: 5, endOffset: 6, text: "After silence.")
    ], engine: .speechAnalyzer, localeIdentifier: "en_US")
    let firstDay = directory.appending(path: "transcripts/2026-12-01.md")
    let secondDay = directory.appending(path: "transcripts/2026-12-02.md")

    try await store.save(transcript)
    #expect(try String(contentsOf: firstDay, encoding: .utf8).contains("**23:58:05** After silence."))
    let saved = try await store.save(transcript) { offset in
        start.addingTimeInterval(offset + (offset >= 5 ? 180 : 0))
    }
    #expect(saved.segments.map(\.wallClockStart) == [start.addingTimeInterval(2), start.addingTimeInterval(185)])
    #expect(try !String(contentsOf: firstDay, encoding: .utf8).contains("After silence."))
    #expect(try String(contentsOf: secondDay, encoding: .utf8).contains("**00:01:05** After silence."))

    try FileManager.default.removeItem(at: secondDay)
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    try await reopened.rebuild()
    #expect(try await reopened.transcript(for: "gap") == saved)
    #expect(try String(contentsOf: firstDay, encoding: .utf8).contains("**23:58:02** Before silence."))
    #expect(try String(contentsOf: secondDay, encoding: .utf8).contains("**00:01:05** After silence."))
    #expect(try await reopened.search("after silence").first?.offsetSeconds == 5)

    await #expect(throws: CocoaError.self) {
        try await reopened.save(transcript) { _ in Date(timeIntervalSinceReferenceDate: .infinity) }
    }
    #expect(try await reopened.transcript(for: "gap") == saved)
    try await reopened.save(transcript)
    #expect(!FileManager.default.fileExists(atPath: secondDay.path))
}

@Test func olderJSONUsesRecordingStartPlusAudioOffset() throws {
    let old = """
        {"recordingID":"old","recordingStart":100,"engine":"speechRecognizer","localeIdentifier":"en_US",
         "segments":[{"startOffset":7,"endOffset":8,"text":"Existing transcript"}]}
        """
    let decoded = try JSONDecoder().decode(Transcript.self, from: Data(old.utf8))
    let segment = try #require(decoded.segments.first)
    #expect(segment.wallClockStart == nil)
    #expect(decoded.startDate(for: segment) == Date(timeIntervalSinceReferenceDate: 107))
}

/// Phase 2b: Keeper judges Private days against each recording's absolute span, not the day index.
@Test func spansCoverAPassageAcrossMidnightAndSkipUnknown() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let iso = ISO8601DateFormatter()
    let start = try #require(iso.date(from: "2026-12-01T23:59:55Z"))
    // One passage from 23:59:55 to 00:00:10: the index files it under Dec 1 only.
    try await store.save(Transcript(recordingID: "night", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 15, text: "Across midnight."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    #expect(try await store.transcriptDay("2026-12-02").passages.isEmpty)
    let end = try #require(iso.date(from: "2026-12-02T00:00:10Z"))
    #expect(try await store.transcript(for: "night")?.coveredSpan == DateInterval(start: start, end: end))
    #expect(try await store.transcript(for: "missing") == nil)
}

/// The span starts at the recording's start, before its first words, and runs to the end of the
/// recorded audio when the source is known.
@Test func spanIncludesSilenceBeforeTheFirstWordsAndAfterTheLast() async throws {
    let iso = ISO8601DateFormatter()
    let start = try #require(iso.date(from: "2026-12-01T23:55:00Z"))
    var transcript = Transcript(recordingID: "quiet", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 360, endOffset: 370, text: "First words at 00:01."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US")
    #expect(transcript.coveredSpan == DateInterval(start: start, end: start.addingTimeInterval(370)))
    transcript.sourceRevision = RecordingRevision(start: start, duration: 7_200, revision: "r1")
    #expect(transcript.coveredSpan == DateInterval(start: start, end: start.addingTimeInterval(7_200)))
}

/// Round 12, Codex finding 2, as on `main`: the open store keeps the zone it was opened in for its
/// whole life. Nothing moves it, so its day index, exports and a committed summary stay in that zone;
/// a store opened later in another zone names days there (its open-time rebuild, as on `main`).
@Test func theOpenStoreKeepsItsZoneAndSummary() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try TranscriptStore(directory: directory, timeZone: chicago)
    let iso = ISO8601DateFormatter()
    let start = try #require(iso.date(from: "2026-12-02T06:15:00Z"))
    try await store.save(Transcript(recordingID: "trip", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Late words."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic committed summary."),
                                        for: store.transcriptDay("2026-12-02")))
    let summaryFile = directory.appending(path: "summaries/2026-12-02.json")
    let committed = try Data(contentsOf: summaryFile)
    #expect(await store.timeZone.identifier == "America/Chicago")
    let day = try await store.transcriptDay("2026-12-02")
    #expect(day.passages.map(\.text) == ["Late words."])
    #expect(day.summary?.text == "Synthetic committed summary.")
    #expect(day.timeZoneIdentifier == "America/Chicago")
    let dayStart = try #require(iso.date(from: "2026-12-02T06:00:00Z"))
    let dayEnd = try #require(iso.date(from: "2026-12-03T06:00:00Z"))
    #expect(day.shown == DateInterval(start: dayStart, end: dayEnd))
    #expect(try await store.daysWithSummaries() == ["2026-12-02"])
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try Data(contentsOf: summaryFile) == committed)
    let stamp = try Data(contentsOf: directory.appending(path: ".transcript-projections"))
    #expect(String(decoding: stamp, as: UTF8.self) == "5 America/Chicago")
    // Keeper's next launch after the iPhone moved: the store opens in the new zone, as on `main`.
    let reopened = try TranscriptStore(directory: directory, timeZone: losAngeles)
    #expect(await reopened.timeZone.identifier == "America/Los_Angeles")
    #expect(try await reopened.transcriptDay("2026-12-01").passages.map(\.text) == ["Late words."])
    #expect(try Data(contentsOf: summaryFile) == committed)
}

/// A store opened in one zone reports the same absolute spans after the iPhone moves to another, so a
/// long-lived store never judges Private days in a stale zone.
@Test func spansDoNotDependOnTheStoreTimeZone() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-02T06:15:00Z"))
    let chicago = try TranscriptStore(directory: directory, timeZone: try #require(TimeZone(identifier: "America/Chicago")))
    try await chicago.save(Transcript(recordingID: "trip", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Early words."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let losAngeles = try TranscriptStore(directory: directory, timeZone: try #require(TimeZone(identifier: "America/Los_Angeles")))
    let fromChicago = try await chicago.transcript(for: "trip")?.coveredSpan
    #expect(try await losAngeles.transcript(for: "trip")?.coveredSpan == fromChicago)
    #expect(fromChicago == DateInterval(start: start, end: start.addingTimeInterval(30)))
}

/// Codex round 4, 6: one actor call searches and reads each match's segments from the saved
/// transcript, so a retranscribed recording is quoted as it is now, never by old offsets.
@Test func searchMatchesReadTheTranscriptAsItIsNow() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(Transcript(recordingID: "dev:1:e1:0:0", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 5, text: "Synthetic lantern at the old offset."),
        TranscriptSegment(startOffset: 5, endOffset: 9, text: "Something else."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let first = try await store.searchMatches("lantern")
    #expect(first.map { $0.segments.map(\.text) } == [["Synthetic lantern at the old offset."]])
    try await store.save(Transcript(recordingID: "dev:1:e1:0:0", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 4, text: "Opening words."),
        TranscriptSegment(startOffset: 40, endOffset: 48, text: "Synthetic lantern, retranscribed."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let again = try await store.searchMatches("lantern")
    #expect(again.count == 1)
    #expect(again.first?.segments.map(\.startOffset) == [40])
    #expect(again.first?.segments.map(\.text) == ["Synthetic lantern, retranscribed."])
    #expect(again.first?.transcript.recordingID == "dev:1:e1:0:0")
    #expect(try await store.searchMatches("old offset").isEmpty)
}

/// Round 5, Codex 1: a transcript's text and its version are read together, the version changes when
/// it is saved again, and a day is read with a snapshot of each transcript in one call.
@Test func snapshotsCarryAVersionThatMovesWithEachSave() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    func save(_ text: String) async throws {
        try await store.save(Transcript(recordingID: "dev:1:e1:10:0", recordingStart: start,
                                        segments: [TranscriptSegment(startOffset: 0, endOffset: 5, text: text)],
                                        engine: .speechAnalyzer, localeIdentifier: "en_US"))
    }
    try await save("First words.")
    let first = try #require(try await store.snapshot(for: "dev:1:e1:10:0"))
    #expect(first.transcript.segments.map(\.text) == ["First words."])
    #expect(await store.versions(of: ["dev:1:e1:10:0", "dev:1:e1:99:0"]) == ["dev:1:e1:10:0": first.version])
    let day = try await store.daySnapshot("2026-12-01")
    #expect(day.day.passages.map(\.text) == ["First words."])
    #expect(day.transcripts["dev:1:e1:10:0"] == first)
    try await save("Second words.")
    let second = try #require(try await store.snapshot(for: "dev:1:e1:10:0"))
    #expect(second.version != first.version)
    #expect(await store.versions(of: ["dev:1:e1:10:0"]) == ["dev:1:e1:10:0": second.version])
    let matches = try await store.searchMatches("second", limit: 5)
    #expect(matches.map(\.version) == [second.version])
}

// MARK: Read-only APIs the AI features use. Synthetic data only.

/// Round 14, Codex finding 3: a search match carries the recording it was found under, so Keeper can tell a saved
/// transcript that names another recording and treat it as untrusted.
@Test func aSearchMatchCarriesTheRecordingItWasFoundUnder() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    let record = try file(containing: "Bluebird", in: directory)
    let text = try String(contentsOf: record, encoding: .utf8)
    let renamed = text.replacingOccurrences(of: #""dev:1:e1:10:0""#, with: #""dev:1:e1:11:0""#)
    try #require(renamed != text)
    try Data(renamed.utf8).write(to: record)
    let match = try #require(try await store.searchMatches("Bluebird").first)
    #expect(match.recordingID == "dev:1:e1:10:0")
    #expect(match.transcript.recordingID == "dev:1:e1:11:0")
}

/// Counts calls, standing in for Keeper's privacy epoch.
private final class EpochCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func advance() { lock.withLock { count += 1 } }
}

private func words(_ id: String, _ text: String, at start: Date) -> Transcript {
    Transcript(recordingID: id, recordingStart: start, segments: [TranscriptSegment(startOffset: 0, endOffset: 5, text: text)],
               engine: .speechAnalyzer, localeIdentifier: "en_US")
}

private func file(containing text: String, in directory: URL) throws -> URL {
    let records = directory.appending(path: "recordings", directoryHint: .isDirectory)
    for file in try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
    where (try? String(contentsOf: file, encoding: .utf8))?.contains(text) == true {
        return file
    }
    throw CocoaError(.fileNoSuchFile)
}

/// Every file under the store's directory, by relative path.
private func everything(in directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    let base = directory.standardizedFileURL.path
    guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return result }
    for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
        result[String(url.standardizedFileURL.path.dropFirst(base.count))] = try Data(contentsOf: url)
    }
    return result
}

/// Round 6, Codex 1: the privacy epoch moves before the transcript's JSON is written and again when
/// the save ends, even when its projections then fail, as `main`'s save does after its JSON write.
/// The callback is in memory only; the save writes what `main` writes.
@Test func everySaveMovesThePrivacyEpochAroundTheWriteEvenWhenProjectionsFail() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let epoch = EpochCounter()
    let store = try TranscriptStore(directory: directory, timeZone: .gmt, privacyChanged: { epoch.advance() })
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "First synthetic words.", at: start))
    #expect(epoch.value == 2)
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic summary."),
                                        for: store.transcriptDay("2026-12-01")))
    #expect(epoch.value == 4)
    // The day's export cannot be written: a folder stands where the file goes.
    let blocker = directory.appending(path: "transcripts/2026-12-01.md", directoryHint: .isDirectory)
    try FileManager.default.removeItem(at: blocker)
    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: blocker.appending(path: "keep"))
    await #expect(throws: (any Error).self) {
        try await store.save(words("dev:1:e1:10:0", "Second synthetic words.", at: start))
    }
    #expect(epoch.value == 6)
    // As on `main`: the JSON, the authoritative copy, was replaced before the export failed.
    #expect(try await store.snapshot(for: "dev:1:e1:10:0")?.transcript.segments.first?.text == "Second synthetic words.")
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-projections").path))
}

/// Round 18: the reads the AI features use write nothing once projections are current, and throw where
/// `main`'s `transcript(for:)` and `transcriptDay` throw.
@Test func theAIReadsWriteNothingAndThrowWhereMainThrows() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let before = try everything(in: directory)
    _ = try await store.snapshot(for: "dev:1:e1:10:0")
    _ = try await store.snapshot(for: "dev:1:e1:99:0")
    _ = await store.versions(of: ["dev:1:e1:10:0", "dev:1:e1:20:0", "dev:1:e1:99:0"])
    _ = try await store.daySnapshot("2026-12-01")
    _ = try await store.searchMatches("synthetic")
    #expect(try everything(in: directory) == before)

    await #expect(throws: CocoaError.self) { try await store.daySnapshot("../2026-12-01") }
    await #expect(throws: CocoaError.self) { try await store.transcriptDay("../2026-12-01") }
    // A record that no longer decodes: each read throws where `main`'s reads throw.
    let record = try file(containing: "Bluebird", in: directory)
    try Data("{\"recordingID\":".utf8).write(to: record)
    await #expect(throws: (any Error).self) { try await store.transcript(for: "dev:1:e1:10:0") }
    await #expect(throws: (any Error).self) { try await store.snapshot(for: "dev:1:e1:10:0") }
    await #expect(throws: (any Error).self) { try await store.transcriptDay("2026-12-01") }
    await #expect(throws: (any Error).self) { try await store.daySnapshot("2026-12-01") }
    await #expect(throws: (any Error).self) { try await store.searchMatches("Bluebird") }
    // The version is a digest of the bytes, so it still names the file as it is; it never matches the
    // version of the transcript read before.
    #expect(await store.versions(of: ["dev:1:e1:10:0"]).count == 1)
    // A missing record is nil, as on `main`.
    #expect(try await store.snapshot(for: "dev:1:e1:99:0") == nil)
}
