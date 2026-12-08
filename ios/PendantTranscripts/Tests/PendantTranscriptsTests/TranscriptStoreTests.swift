import Foundation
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
    #expect(String(decoding: stamp, as: UTF8.self) == "3 America/Chicago")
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

/// Round 5, Codex 8: an offset too large to show is refused on save. Round 12, Codex finding 1: a saved
/// file holding one is read as `main` reads it.
@Test func hugeOffsetsAreRefusedOnSaveAndReadAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let huge = Transcript(recordingID: "dev:1:e1:10:0", recordingStart: start,
                          segments: [TranscriptSegment(startOffset: 0, endOffset: 1e300, text: "Words.")],
                          engine: .speechAnalyzer, localeIdentifier: "en_US")
    #expect(!huge.isWellFormed)
    await #expect(throws: (any Error).self) { try await store.save(huge) }
    try await store.save(Transcript(recordingID: "dev:1:e1:10:0", recordingStart: start,
                                    segments: [TranscriptSegment(startOffset: 0, endOffset: 5, text: "Words.")],
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let records = directory.appending(path: "recordings", directoryHint: .isDirectory)
    let file = try #require(try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil).first)
    let text = try String(contentsOf: file, encoding: .utf8)
    try Data(text.replacingOccurrences(of: #""endOffset":5"#, with: #""endOffset":1e300"#).utf8).write(to: file)
    #expect(try String(contentsOf: file, encoding: .utf8) != text)
    #expect(try await store.snapshot(for: "dev:1:e1:10:0")?.transcript.segments.first?.endOffset == 1e300)
}

/// A transcript saved over the limit (written straight to its file, as an older build or a restored
/// backup could leave it): one second past `Transcript.maximumOffset` on the day's other record.
private func overLimitDay(in directory: URL, store: TranscriptStore, start: Date) async throws -> URL {
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let record = try file(containing: "Bluebird", in: directory)
    let text = try String(contentsOf: record, encoding: .utf8)
    let over = text.replacingOccurrences(of: #""endOffset":5"#, with: #""endOffset":100000001"#)
    try #require(over != text)
    try Data(over.utf8).write(to: record)
    return record
}

/// Round 12, Codex finding 1, as on `main`: a saved record with an offset over the limit is read, not
/// treated as damaged. The rebuild, a save of another recording on its day, search and the day all
/// work, the queue reports nothing, and the record itself is never rewritten or lost.
@Test func anOverLimitRecordIsReadAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let record = try await overLimitDay(in: directory, store: store, start: start)
    let recordBytes = try Data(contentsOf: record)
    try await store.rebuild()
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-projections").path))
    #expect(try await store.search("Bluebird").map(\.recordingID) == ["dev:1:e1:10:0"])
    #expect(try await store.search("Kestrel").map(\.recordingID) == ["dev:1:e1:20:0"])
    #expect(try await store.transcriptDay("2026-12-01").passages.map(\.text)
        == ["Bluebird synthetic words.", "Kestrel synthetic words."])
    #expect(try await store.damagedRecords(among: ["dev:1:e1:10:0"]).isEmpty)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [])) { nil }
    let unchanged = [TranscriptionRecording(id: "dev:1:e1:10:0", start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    #expect(try await queue.refresh(unchanged) == 0)
    try await queue.run(unchanged, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == nil)
    #expect(try Data(contentsOf: record) == recordBytes)
}

/// Round 12, Codex finding 3, as on `main`: a day holding an over-limit record is summarised on the
/// first run, after which nothing asks for another charging wake.
@Test func anOverLimitDayIsSummarisedOnceAndNeedsNoMoreWakes() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    _ = try await overLimitDay(in: directory, store: store, start: start)
    try await store.rebuild()
    #expect(try await store.daysNeedingSummary() == ["2026-12-01"])
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [])) { nil }
    #expect(try await queue.needsCharging())
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try await store.transcriptDay("2026-12-01").summary != nil)
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try await !queue.needsCharging())
}

// MARK: Round 6 review findings on PR #28 (Codex 1, 4 and 8). Synthetic data only.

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

/// Codex 1: the store moves the privacy epoch at the transcript's JSON write itself, so a save whose
/// projections then fail still refuses text read before it.
@Test func everySaveMovesThePrivacyEpochAtTheWriteEvenWhenProjectionsFail() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let epoch = EpochCounter()
    let store = try TranscriptStore(directory: directory, timeZone: .gmt, privacyChanged: { epoch.advance() })
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "First synthetic words.", at: start))
    let afterFirst = epoch.value
    #expect(afterFirst >= 1)
    // The day's export cannot be written: a folder stands where the file goes.
    let blocker = directory.appending(path: "transcripts/2026-12-01.md", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: blocker)
    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: blocker.appending(path: "keep"))
    // Round 17: the record and the search index are committed before the export, so the save stands
    // and the day is listed as stale.
    try await store.save(words("dev:1:e1:10:0", "Second synthetic words.", at: start))
    #expect(epoch.value > afterFirst)
    // The JSON, the authoritative copy, was replaced.
    #expect(try await store.snapshot(for: "dev:1:e1:10:0")?.transcript.segments.first?.text == "Second synthetic words.")
    let marker = directory.appending(path: ".transcript-exports-stale")
    #expect(try JSONDecoder().decode([String].self, from: Data(contentsOf: marker)) == ["2026-12-01"])
    #expect(try await store.search("Second").map(\.recordingID) == ["dev:1:e1:10:0"])
    // Once the export can be written, the next read after a write rewrites it and clears the list.
    try FileManager.default.removeItem(at: blocker)
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(86_400)))
    #expect(try await store.transcriptDay("2026-12-01").passages.map(\.text) == ["Second synthetic words."])
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(try String(contentsOf: blocker, encoding: .utf8).contains("Second synthetic words."))
}

/// Codex major 4: a scan that could not read some pages makes a recording look shorter. Automatic
/// transcription never replaces a transcript with one made from fewer of the same recording's pages.
@Test func aTranscriptIsNeverReplacedByOneFromFewerPages() async throws {
    let full = RecordingRevision(start: .distantPast, duration: 60, revision: "10:20:11")
    #expect(RecordingRevision(start: .distantPast, duration: 30, revision: "10:15:6").coversFewerPages(than: full))
    // Malformed (11 pages from 10 to 20, not 10): names no pages, so it never counts as fewer.
    #expect(!RecordingRevision(start: .distantPast, duration: 50, revision: "10:20:10").coversFewerPages(than: full))
    #expect(!RecordingRevision(start: .distantPast, duration: 70, revision: "10:22:13").coversFewerPages(than: full))
    #expect(!RecordingRevision(start: .distantPast, duration: 30, revision: "11:15:5").coversFewerPages(than: full))
    #expect(!RecordingRevision(start: .distantPast, duration: 30, revision: "3").coversFewerPages(than: full))

    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Complete synthetic words.", at: start), sourceRevision: full, wallClockAt: nil)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [])) { nil }
    let shorter = TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:15:6")
    let longer = TranscriptionRecording(id: id, start: start, duration: 70, revision: "10:22:13")
    #expect(try await queue.pending(in: [shorter]).isEmpty)
    #expect(try await queue.pending(in: [longer]).map(\.id) == [id])
    // Even when asked directly, the save is refused and the complete transcript stays.
    let saved = try await store.transcript(for: id)
    #expect(try await store.saveAutomatically(words(id, "Partial.", at: start), recording: shorter, replacing: saved) == .kept)
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Complete synthetic words.")
}

private func file(containing text: String, in directory: URL) throws -> URL {
    let records = directory.appending(path: "recordings", directoryHint: .isDirectory)
    for file in try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
    where (try? String(contentsOf: file, encoding: .utf8))?.contains(text) == true {
        return file
    }
    throw CocoaError(.fileNoSuchFile)
}

/// Round 7, Codex blocker 3: the commit rule is in the store, so a manual Transcribe (`store.save`)
/// from a scan that could not read some of the saved transcript's pages is refused with a reason, and
/// the fuller transcript stays. A clean read of a genuinely shorter recording replaces it, as on `main`.
@Test func aManualSaveNeverOverwritesAFullerTranscriptFromAnIncompleteRead() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let full = RecordingRevision(start: start, duration: 60, revision: "10:20:11")
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    try await store.save(words(id, "Complete synthetic words.", at: start), sourceRevision: full, wallClockAt: nil)
    // Page 16 unreadable now, or the scan's problems unknown: refused, and the reason is the owner's.
    for unreadable: [ClosedRange<UInt32>]? in [[16...16], nil] {
        await #expect(throws: TranscriptSaveRefusal.fullerTranscriptKept) {
            try await store.save(words(id, "Partial.", at: start), sourceRevision: shorter, wallClockAt: nil, unreadablePages: unreadable)
        }
    }
    #expect(TranscriptSaveRefusal.fullerTranscriptKept.localizedDescription
        == "Some of this recording can't be read right now, so Keeper kept the fuller transcript.")
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Complete synthetic words.")
    // A problem only outside the saved range: a confirmed regrouping, saved as on `main`.
    try await store.save(words(id, "Regrouped.", at: start), sourceRevision: shorter, wallClockAt: nil, unreadablePages: [30...31])
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Regrouped.")
    // A longer or equal read replaces it too.
    try await store.save(words(id, "Grown.", at: start), sourceRevision: full, wallClockAt: nil, unreadablePages: nil)
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Grown.")
}

/// Round 7, Codex major 4 and Gemini G3: a malformed saved revision never blocks transcribing again;
/// an incomplete read keeps the old transcript; a confirmed regrouping is queued and replaces it, as on
/// `main`.
@Test func onlyAnIncompleteReadKeepsTheFullerTranscript() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Shorter synthetic words.")])) { nil }
    let incomplete = TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:15:6", unreadablePages: [16...20])
    let unknown = TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:15:6")
    let regrouped = TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:15:6", unreadablePages: [])
    // A saved revision that does not add up (5 pages from 10 to 20) names no pages: not fuller.
    try await store.save(words(id, "Old synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:20:5"), wallClockAt: nil)
    #expect(try await queue.pending(in: [unknown]).map(\.id) == [id])
    // A well-formed fuller transcript.
    try await store.save(words(id, "Complete synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:20:11"), wallClockAt: nil)
    #expect(try await queue.pending(in: [incomplete]).isEmpty)
    #expect(try await queue.pending(in: [unknown]).isEmpty)
    #expect(try await queue.pending(in: [regrouped]).map(\.id) == [id])
    try await queue.run([regrouped], deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Shorter synthetic words.")
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

/// Every file under `directory`, by relative path, with its bytes.
private func everything(in directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for path in FileManager.default.subpaths(atPath: directory.path) ?? [] {
        var isDirectory: ObjCBool = false
        let url = directory.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
        result[path] = try Data(contentsOf: url)
    }
    return result
}

/// Round 14, Codex finding 1: the refusal of a transcript from an incomplete read only reads, so it
/// writes nothing at all, the projection stamp and search index included. A confirmed regrouping then
/// writes exactly the files `main` writes, with no backup copy, so it never needs more space than
/// `main` does.
@Test func aRefusedSaveWritesNothingAndARegroupingWritesAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Complete synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:20:11"), wallClockAt: nil)
    try await store.save(words("dev:1:e1:30:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let before = try everything(in: directory)
    #expect(before[".transcript-projections"] != nil)
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    await #expect(throws: TranscriptSaveRefusal.fullerTranscriptKept) {
        try await store.save(words(id, "Partial.", at: start), sourceRevision: shorter, wallClockAt: nil, unreadablePages: [16...16])
    }
    #expect(try everything(in: directory) == before)
    try await store.save(words(id, "Regrouped.", at: start), sourceRevision: shorter, wallClockAt: nil, unreadablePages: [])
    let after = try everything(in: directory)
    #expect(Set(after.keys) == Set(before.keys))
    #expect(!after.keys.contains { $0.contains("replaced") })
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Regrouped.")
}

/// The transcript library's own files (records, exports, summaries) by path relative
/// to `directory`, with their bytes. The search index, its stamp and the queue status are projections
/// and bookkeeping that `main` deletes or rewrites when it refuses, so they are not compared.
private func files(in directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for path in FileManager.default.subpaths(atPath: directory.path) ?? [] {
        guard !path.contains("transcript-search"), !path.contains(".transcript-projections"),
              !path.contains("auto-transcription") else { continue }
        var isDirectory: ObjCBool = false
        let url = directory.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
        result[path] = try Data(contentsOf: url)
    }
    return result
}

/// Whether these words survive in a transcript record, an export or a summary under `directory`.
private func survives(_ text: String, in directory: URL) throws -> Bool {
    try files(in: directory).values.contains { String(decoding: $0, as: UTF8.self).contains(text) }
}

private func damage(_ record: URL) throws -> Data {
    let bytes = Data(try Data(contentsOf: record).prefix(40))
    try bytes.write(to: record)
    return bytes
}

/// Review at f340bd5, as changed in round 17: a damaged record (truncated, or a missing field) stops the
/// rebuild as on `main`, and the rebuild now leaves everything exactly as it was, the search database
/// and its stamp included, so reads of other days keep working. The damaged record's day is never read
/// or rewritten: its snapshot and a save of another recording on that day throw, and automatic
/// transcription skips it. No record, export or summary changes. A manual save of the damaged
/// recording itself replaces it, as `main` does while its projections are current.
@Test func aDamagedRecordStopsTheStoreAsOnMain() async throws {
    enum Kind: CaseIterable { case truncated, missingField }
    for kind in Kind.allCases {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let bluebird = "dev:1:e1:10:0"
        let revision = RecordingRevision(start: start, duration: 30, revision: "10:12:3")
        try await store.save(words(bluebird, "Bluebird synthetic words.", at: start), sourceRevision: revision, wallClockAt: nil)
        try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
        try await store.save(words("dev:1:e1:30:0", "Wren synthetic words.", at: start.addingTimeInterval(86_400)))
        #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                            for: store.transcriptDay("2026-12-01")))
        let record = try file(containing: "Bluebird", in: directory)
        switch kind {
        case .truncated: _ = try damage(record)
        case .missingField: try Data(#"{"recordingID":"dev:1:e1:10:0"}"#.utf8).write(to: record)
        }
        let all = try everything(in: directory)
        let before = try files(in: directory)
        await #expect(throws: (any Error).self, "\(kind)") { try await store.rebuild() }
        #expect(try everything(in: directory) == all, "\(kind)")
        #expect(Set(try await store.search("Kestrel").map(\.recordingID)) == ["dev:1:e1:20:0"], "\(kind)")
        #expect(try await store.transcriptDay("2026-12-02").passages.map(\.text) == ["Wren synthetic words."], "\(kind)")
        await #expect(throws: (any Error).self, "\(kind)") { try await store.daySnapshot("2026-12-01") }
        await #expect(throws: (any Error).self, "\(kind)") {
            try await store.save(words("dev:1:e1:20:0", "Kestrel by hand.", at: start.addingTimeInterval(600)))
        }
        #expect(try files(in: directory) == before, "\(kind)")
        let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
            .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
        let grown = [TranscriptionRecording(id: bluebird, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
        try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
        #expect(try files(in: directory) == before, "\(kind)")
        #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == [bluebird], "\(kind)")
        try await store.save(words(bluebird, "Bluebird by hand.", at: start))
        #expect(try await store.transcript(for: bluebird)?.segments.first?.text == "Bluebird by hand.", "\(kind)")
        #expect(Set(try await store.search("Kestrel").map(\.recordingID)) == ["dev:1:e1:20:0"], "\(kind)")
    }
}

/// Review at f340bd5, Codex regression 1: the rebuild of a store reopened in a new zone interrupted
/// after SQLite moved a recording from Dec 2 to Dec 1, then that recording's JSON damaged. As on `main`, every save is
/// refused, automatic or manual, and Dec 1's and Dec 2's exports, Dec 2's committed summary and the
/// original words all stay.
@Test func aDirtyIndexFromAnotherZoneRefusesEverySave() async throws {
    let directory = try temporaryDirectory()
    let other = try temporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: other)
    }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try TranscriptStore(directory: directory, timeZone: chicago)
    // Dec 2 in Chicago, Dec 1 in Los Angeles.
    let late = try #require(ISO8601DateFormatter().date(from: "2026-12-02T06:15:00Z"))
    let evening = try #require(ISO8601DateFormatter().date(from: "2026-12-02T18:00:00Z"))
    let bluebird = "dev:1:e1:10:0"
    let kestrel = "dev:1:e1:20:0"
    try await store.save(words(bluebird, "Bluebird late words.", at: late),
                         sourceRevision: RecordingRevision(start: late, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    try await store.save(words(kestrel, "Kestrel evening words.", at: evening),
                         sourceRevision: RecordingRevision(start: evening, duration: 30, revision: "20:22:3"), wallClockAt: nil)
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic committed summary."),
                                        for: store.transcriptDay("2026-12-02")))
    // The interrupted rebuild: SQLite in Los Angeles days, exports and summary still Chicago's, no stamp.
    let copy = other.appending(path: "library", directoryHint: .isDirectory)
    try FileManager.default.copyItem(at: directory, to: copy)
    try await TranscriptStore(directory: copy, timeZone: losAngeles).rebuild()
    let database = directory.appending(path: "transcript-search.sqlite3")
    try FileManager.default.removeItem(at: database)
    try FileManager.default.copyItem(at: copy.appending(path: "transcript-search.sqlite3"), to: database)
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    let damagedBytes = try damage(file(containing: "Bluebird", in: directory))
    let before = try files(in: directory)

    let relaunched = try TranscriptStore(directory: directory, timeZone: losAngeles)
    let saved = try await relaunched.transcript(for: kestrel)
    let grown = TranscriptionRecording(id: kestrel, start: evening, duration: 50, revision: "20:24:5", unreadablePages: [])
    await #expect(throws: (any Error).self) {
        try await relaunched.saveAutomatically(words(kestrel, "Kestrel retranscribed.", at: evening), recording: grown, replacing: saved)
    }
    let queue = AutoTranscriptionQueue(store: relaunched, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Kestrel retranscribed.")])) { nil }
    await #expect(throws: (any Error).self) {
        try await queue.run([grown], deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    }
    await #expect(throws: (any Error).self) { try await relaunched.save(words(bluebird, "Bluebird by hand.", at: late)) }
    await #expect(throws: (any Error).self) { try await relaunched.save(words(kestrel, "Kestrel by hand.", at: evening)) }
    #expect(try files(in: directory) == before)
    #expect(try survives("Bluebird late words.", in: directory))
    #expect(try survives("Synthetic committed summary.", in: directory))
    #expect(before.values.contains(damagedBytes))
}

/// Review at f340bd5, Codex regression 2, as changed in round 17: a record that decodes but names
/// another recording (one digit changed) stops the rebuild, as on `main`, and the rebuild leaves every
/// file exactly as it was, the search database and stamp included; the day still reads, with its summary.
@Test func aRecordWithAnotherRecordingsIDStopsTheRebuild() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                        for: store.transcriptDay("2026-12-01")))
    let record = try file(containing: "Bluebird", in: directory)
    let text = try String(contentsOf: record, encoding: .utf8)
    let renamed = text.replacingOccurrences(of: #""dev:1:e1:10:0""#, with: #""dev:1:e1:11:0""#)
    try #require(renamed != text)
    try Data(renamed.utf8).write(to: record)
    let before = try everything(in: directory)
    await #expect(throws: (any Error).self) { try await store.rebuild() }
    #expect(try everything(in: directory) == before)
    #expect(try await store.transcriptDay("2026-12-01").summary?.text == "Synthetic day note.")
    #expect(Set(try await store.search("Kestrel").map(\.recordingID)) == ["dev:1:e1:20:0"])
    #expect(try everything(in: directory) == before)
    #expect(try survives("Synthetic day note.", in: directory))
}

/// Review at a32728c, Codex finding 2, as on `main`: a summary save interrupted after its JSON was
/// committed and before the Markdown, then the other of the day's two records damaged. The rebuild,
/// a summary save, automatic transcription and a manual save all refuse, and the committed summary
/// and the day's export stay.
@Test func anInterruptedSummarySaveKeepsItsSummary() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let day = "2026-12-01"
    let bluebird = "dev:1:e1:10:0"
    try await store.save(words(bluebird, "Bluebird morning words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    try await store.save(words("dev:1:e1:20:0", "Kestrel noon words.", at: start.addingTimeInterval(600)))
    let export = directory.appending(path: "transcripts/\(day).md")
    let beforeSummary = try Data(contentsOf: export)
    let shown = try await store.transcriptDay(day)
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic committed summary."), for: shown))
    let summaryFile = directory.appending(path: "summaries/\(day).json")
    let committed = try Data(contentsOf: summaryFile)
    // Interrupted after the summary JSON: the export not yet rewritten, the stamp not yet written.
    try beforeSummary.write(to: export)
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    _ = try damage(file(containing: "Kestrel", in: directory))

    await #expect(throws: (any Error).self) { try await store.rebuild() }
    await #expect(throws: (any Error).self) {
        try await store.saveSummary(DailySummary(engine: .extractive, text: "Without Kestrel."), for: shown)
    }
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let grown = [TranscriptionRecording(id: bluebird, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
    await #expect(throws: (any Error).self) {
        try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    }
    await #expect(throws: (any Error).self) { try await store.save(words(bluebird, "Bluebird by hand.", at: start)) }
    #expect(try Data(contentsOf: summaryFile) == committed)
    #expect(try Data(contentsOf: export) == beforeSummary)
    #expect(try await store.transcript(for: bluebird)?.segments.first?.text == "Bluebird morning words.")
}

/// Round 13 (Gemini, and Codex finding 2), as on `main`: a recording whose indexed revision matches is
/// not read at all, so a damaged record there is neither reported nor touched. Once its recording
/// changes, the queue reads it, and the damaged record is skipped and reported, never replaced.
@Test func aDamagedRecordIsReportedOnlyOnceItsRecordingChanges() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let record = try file(containing: "Bluebird", in: directory)
    let damagedBytes = try damage(record)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let unchanged = [TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    #expect(try await queue.refresh(unchanged) == 0)
    try await queue.run(unchanged, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    var status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == nil && status.lastFailure == nil && status.queuedCount == 0)
    let grown = [TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
    #expect(try await queue.refresh(grown) == 0)
    try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == [id] && status.lastFailure == nil && status.queuedCount == 0)
    #expect(try Data(contentsOf: record) == damagedBytes)
}

/// A record damaged after the index was built, with its day's index still current. As on `main`, an
/// automatic save of another recording on that day stops at the day's export: the export and summary
/// stay, the failure is reported, and every later read or save refuses.
@Test func aDayListingADamagedRecordIsNeverRewrittenAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let day = "2026-12-01"
    let kestrel = "dev:1:e1:20:0"
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words(kestrel, "Kestrel synthetic words.", at: start.addingTimeInterval(600)),
                         sourceRevision: RecordingRevision(start: start.addingTimeInterval(600), duration: 30, revision: "20:22:3"),
                         wallClockAt: nil)
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                        for: store.transcriptDay(day)))
    let record = try file(containing: "Bluebird", in: directory)
    let damagedBytes = try damage(record)
    let export = directory.appending(path: "transcripts/\(day).md")
    let exportBytes = try Data(contentsOf: export)
    let summaryBytes = try Data(contentsOf: directory.appending(path: "summaries/\(day).json"))

    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Kestrel retranscribed.")])) { nil }
    let grown = [TranscriptionRecording(id: kestrel, start: start.addingTimeInterval(600), duration: 50, revision: "20:24:5",
                                        unreadablePages: [])]
    try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.autoTranscriptionStatus().lastFailure != nil)
    await #expect(throws: (any Error).self) { try await store.transcriptDay(day) }
    #expect(try Data(contentsOf: export) == exportBytes)
    #expect(try Data(contentsOf: directory.appending(path: "summaries/\(day).json")) == summaryBytes)
    #expect(try Data(contentsOf: record) == damagedBytes)
    #expect(try survives("Kestrel synthetic words.", in: directory))
}

/// Review at c61f5d4, Codex blocker 2: a record damaged after the queue selected it is read as
/// damaged, not missing, whether the damage lands before the queue reads it for the commit (here,
/// while the queue checks the engine) or during recognition. Automatic transcription skips it and
/// reports it, where `main` would count a failed attempt; nothing is written either way.
@Test func aRecordDamagedAfterSelectionIsNeverReplaced() async throws {
    final class Damage: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () throws -> Void)?
        func set(_ action: (@Sendable () throws -> Void)?) { lock.withLock { self.action = action } }
        func run() throws { try lock.withLock { action }?() }
    }
    enum Moment: CaseIterable { case beforeTheQueueReadsIt, duringRecognition }
    for moment in Moment.allCases {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let id = "dev:1:e1:10:0"
        let saved = RecordingRevision(start: start, duration: 30, revision: "10:12:3")
        try await store.save(words(id, "Bluebird synthetic words.", at: start), sourceRevision: saved, wallClockAt: nil)
        let record = try file(containing: "Bluebird", in: directory)
        let exportFile = directory.appending(path: "transcripts/2026-12-01.md")
        let original = try String(contentsOf: exportFile, encoding: .utf8)
        let damagedBytes = Data(try Data(contentsOf: record).prefix(40))
        let damage = Damage()
        damage.set { try damagedBytes.write(to: record) }

        let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
            .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) {
            // Runs after the work is selected, before any record is read for its commit.
            if moment == .beforeTheQueueReadsIt { try damage.run() }
            return nil
        }
        let longer = [TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
        #expect(try await queue.pending(in: longer).map(\.id) == [id])
        try await queue.run(longer, deadline: Date().addingTimeInterval(30)) { _ in
            if moment == .duringRecognition { try damage.run() }
            return URL(fileURLWithPath: "/synthetic.wav")
        }
        #expect(try Data(contentsOf: record) == damagedBytes, "\(moment)")
        #expect(try String(contentsOf: exportFile, encoding: .utf8) == original, "\(moment)")
        let status = try await store.autoTranscriptionStatus()
        #expect(status.damagedRecordIDs == [id] && status.lastFailure == nil && status.queuedCount == 0, "\(moment)")
    }
}

/// A record damaged while a save runs (here, at the save's own write): as on `main`, the day the save
/// would rewrite lists it, so reading that day throws and its export is left as it is.
@Test func aRecordDamagedDuringASaveStopsItsDayBeingRewritten() async throws {
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?
        func set(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
        func run() { lock.withLock { () -> (@Sendable () -> Void)? in defer { action = nil }; return action }?() }
    }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let once = Once()
    let store = try TranscriptStore(directory: directory, timeZone: .gmt, privacyChanged: { once.run() })
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let export = directory.appending(path: "transcripts/2026-12-01.md")
    let exportBytes = try Data(contentsOf: export)
    let kestrel = try file(containing: "Kestrel", in: directory)
    once.set { _ = try? damage(kestrel) }
    await #expect(throws: (any Error).self) {
        try await store.save(words("dev:1:e1:10:0", "Bluebird again.", at: start))
    }
    #expect(try Data(contentsOf: export) == exportBytes)
    #expect(try survives("Kestrel synthetic words.", in: directory))
}

// MARK: Round 13 review of PR #28 at 446d760 (Codex). Each test expects what `main` keeps.

/// Flips `key` to `flipped` (one bit) inside the saved JSON object `field` of `record`.
private func flip(_ key: String, to flipped: String, inside field: String, of record: URL) throws {
    var text = try String(contentsOf: record, encoding: .utf8)
    let open = try #require(text.range(of: "\"\(field)\":{"))
    let close = try #require(text.range(of: "}", range: open.upperBound..<text.endIndex))
    let found = try #require(text.range(of: "\"\(key)\"", range: open.upperBound..<close.lowerBound))
    text.replaceSubrange(found, with: "\"\(flipped)\"")
    try Data(text.utf8).write(to: record)
}

/// Finding 2: recording A, transcribed and summarised, then its JSON made unreadable (here a link to
/// itself); healthy recording B queued on another day. As on `main`, A is not read, one run saves B,
/// and with its day summarised nothing asks for another wake. A's file is left as it is.
@Test func anUnreadableRecordNeverStallsOtherWork() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let bluebird = "dev:1:e1:10:0"
    let kestrel = "dev:1:e1:20:0"
    try await store.save(words(bluebird, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    let record = try file(containing: "Bluebird", in: directory)
    try FileManager.default.removeItem(at: record)
    try FileManager.default.createSymbolicLink(at: record, withDestinationURL: record)
    #expect(throws: (any Error).self) { try Data(contentsOf: record) }

    let next = start.addingTimeInterval(86_400)
    let recordings = [
        TranscriptionRecording(id: bluebird, start: start, duration: 30, revision: "10:12:3", unreadablePages: []),
        TranscriptionRecording(id: kestrel, start: next, duration: 30, revision: "20:22:3", unreadablePages: []),
    ]
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Kestrel synthetic words.")])) { nil }
    #expect(try await queue.refresh(recordings) == 1)
    try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.transcript(for: kestrel)?.segments.first?.text == "Kestrel synthetic words.")
    let status = try await store.autoTranscriptionStatus()
    #expect(status.queuedCount == 0 && status.lastFailure == nil && status.attempts?[kestrel] == nil)
    // Its revision matches the index, so it is not read, as on `main`.
    #expect(status.damagedRecordIDs == nil)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try await !queue.needsCharging())
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: record.path) == record.path)
}

/// Finding 3: a queue status file whose damage list cannot be read (a `null` entry, or not a list) still
/// reads, as on `main`, which has no such field: the cursor, attempts and count are kept, bad entries
/// are dropped, and the next run processes healthy work at once.
/// Round 16: a damage list an earlier build saved in the status file, well formed or not, is read and
/// ignored; the queue runs, and the file it writes holds only `main`'s fields.
@Test func aMalformedDamageListNeverDisablesTheQueue() async throws {
    for list in [#"[null,"dev:1:e1:90:0",3]"#, "7", #"{"x":1}"#] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        var status = AutoTranscriptionStatus()
        status.queuedCount = 1
        status.cursor = .init(start: start.addingTimeInterval(-60), id: "dev:1:e1:5:0")
        status.attempts = ["dev:1:e1:5:0": .init(revision: RecordingRevision(start: start, duration: 10, revision: "5:5:1"), count: 2)]
        status.lastFailure = "Synthetic failure."
        var text = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        #expect(!text.contains("damagedRecordIDs"))
        text.removeLast()
        text += #","damagedRecordIDs":\#(list)}"#
        try Data(text.utf8).write(to: directory.appending(path: "auto-transcription.json"))
        let read = try await store.autoTranscriptionStatus()
        #expect(read.cursor == status.cursor && read.attempts == status.attempts && read.queuedCount == 1, "\(list)")
        #expect(read.lastFailure == "Synthetic failure.", "\(list)")
        #expect(read.damagedRecordIDs == nil, "\(list)")

        let id = "dev:1:e1:10:0"
        let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
            .init(startOffset: 0, endOffset: 1, text: "Healthy synthetic words.")])) { nil }
        try await queue.run([TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:12:3", unreadablePages: [])],
                            deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
        #expect(try await store.transcript(for: id)?.segments.first?.text == "Healthy synthetic words.", "\(list)")
        #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == nil, "\(list)")
        let saved = try Data(contentsOf: directory.appending(path: "auto-transcription.json"))
        #expect(saved.range(of: Data("damagedRecordIDs".utf8)) == nil, "\(list)")
    }
}

/// Finding 5: a manual save with no revision never reads the saved file, so one that cannot be read is
/// replaced, as on `main`. With a revision the store must compare, so it refuses before writing.
@Test func onlyASaveWithARevisionReadsTheSavedFile() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start))
    let record = try file(containing: "Bluebird", in: directory)
    func unreadable() throws {
        try? FileManager.default.removeItem(at: record)
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: record)
    }
    try unreadable()
    await #expect(throws: (any Error).self) {
        try await store.save(words(id, "With a revision.", at: start),
                             sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: record.path) == record.path)
    try await store.save(words(id, "Without a revision.", at: start))
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Without a revision.")
}

/// Finding 6: a manual save of another revision lands while the queue is recognising. As on `main`, the
/// automatic save is not made and the recording stays counted, so Keeper asks for another wake.
@Test func aManualSaveOfAnotherRevisionKeepsTheRecordingQueued() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Automatic synthetic words.")])) { nil }
    let recording = TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])
    try await queue.run([recording], deadline: Date().addingTimeInterval(30)) { _ in
        try await store.save(words(id, "Manual synthetic words.", at: start),
                             sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
        return URL(fileURLWithPath: "/synthetic.wav")
    }
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Manual synthetic words.")
    let status = try await store.autoTranscriptionStatus()
    #expect(status.queuedCount == 1 && status.attempts?[id] == nil && status.lastFailure == nil)
    #expect(try await queue.needsCharging())
}

/// Round 13 (Gemini): recordings whose records must be read because their recording changed. One
/// record cannot be read (permission denied; as root, which reads anyway, a link to itself), one is
/// corrupt, and a third recording is new. As on `main`, the unreadable one is a failed attempt and stays
/// queued; the corrupt one is skipped and reported; the new one is saved in the same run. Neither old
/// file is written.
@Test func anUnreadableOrCorruptRecordNeverStopsTheRun() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let bluebird = "dev:1:e1:10:0", wren = "dev:1:e1:30:0", kestrel = "dev:1:e1:50:0"
    try await store.save(words(bluebird, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    try await store.save(words(wren, "Wren synthetic words.", at: start.addingTimeInterval(600)),
                         sourceRevision: RecordingRevision(start: start.addingTimeInterval(600), duration: 30, revision: "30:32:3"),
                         wallClockAt: nil)
    let unreadable = try file(containing: "Bluebird", in: directory)
    let original = try Data(contentsOf: unreadable)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
    let denied = (try? Data(contentsOf: unreadable)) == nil
    if !denied {
        try FileManager.default.removeItem(at: unreadable)
        try FileManager.default.createSymbolicLink(at: unreadable, withDestinationURL: unreadable)
    }
    let corrupt = try file(containing: "Wren", in: directory)
    let corruptBytes = try damage(corrupt)

    let next = start.addingTimeInterval(86_400)
    let recordings = [
        TranscriptionRecording(id: bluebird, start: start, duration: 50, revision: "10:14:5", unreadablePages: []),
        TranscriptionRecording(id: wren, start: start.addingTimeInterval(600), duration: 50, revision: "30:34:5", unreadablePages: []),
        TranscriptionRecording(id: kestrel, start: next, duration: 30, revision: "50:52:3", unreadablePages: []),
    ]
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed synthetic words.")])) { nil }
    #expect(try await queue.refresh(recordings) == 2)
    try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.transcript(for: kestrel)?.segments.first?.text == "Retranscribed synthetic words.")
    let status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == [wren])
    #expect(status.lastFailure?.hasPrefix(bluebird) == true)
    #expect(status.attempts?[bluebird]?.count == 1 && status.attempts?[kestrel] == nil)
    #expect(status.queuedCount == 1)
    #expect(try await queue.needsCharging())
    #expect(try Data(contentsOf: corrupt) == corruptBytes)
    if denied {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        #expect(try Data(contentsOf: unreadable) == original)
    } else {
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: unreadable.path) == unreadable.path)
    }
}

// MARK: Round 14 review of PR #28 at 232c5cd (Codex). Each test expects what `main` keeps, or a refusal
// before any write.

/// Finding 3: a search match carries the recording it was found under, so Keeper can tell a saved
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

/// Finding 6: a refresh reports the damaged records it finds with the count, and clears them once none
/// is found.
@Test func aRefreshReportsTheDamageItFinds() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let record = try file(containing: "Bluebird", in: directory)
    let original = try Data(contentsOf: record)
    _ = try damage(record)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [])) { nil }
    let grown = [TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
    #expect(try await queue.refresh(grown) == 0)
    var status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == [id] && status.queuedCount == 0)
    try original.write(to: record)
    #expect(try await queue.refresh(grown) == 1)
    status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == nil && status.queuedCount == 1)
}

// MARK: Round 14 review of PR #28 at 232c5cd (Gemini), and round 15 at c286e54 (Codex). The saved
// record holds exactly `main`'s fields, so every save writes the bytes `main` writes.

/// `main`'s `Transcript` as `main` encodes and decodes it: six fields, in `main`'s order.
private struct MainTranscript: Codable, Equatable {
    let recordingID: String
    let recordingStart: Date
    let segments: [TranscriptSegment]
    let engine: Transcript.Engine
    let localeIdentifier: String
    let sourceRevision: RecordingRevision?

    init(_ transcript: Transcript) {
        recordingID = transcript.recordingID
        recordingStart = transcript.recordingStart
        segments = transcript.segments
        engine = transcript.engine
        localeIdentifier = transcript.localeIdentifier
        sourceRevision = transcript.sourceRevision
    }
}

/// The bytes `main` writes for a transcript: `main`'s six fields, encoded as `main` encodes them.
private func mainBytes(_ transcript: Transcript) -> Data {
    (try? JSONEncoder().encode(MainTranscript(transcript))) ?? Data()
}

/// Whether `data` is what `main` writes for `transcript`: the same length and the same JSON, key for
/// key and value for value. `JSONEncoder` does not fix the order of keys, on `main` either, so two
/// encodings of one value can differ only in that order.
private func isMainsRecord(_ data: Data, for transcript: Transcript) -> Bool {
    let main = mainBytes(transcript)
    guard data.count == main.count,
          let saved = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary,
          let expected = (try? JSONSerialization.jsonObject(with: main)) as? NSDictionary else { return false }
    return saved.isEqual(expected)
}

/// A record as an earlier build of this PR saved it, with `wallClockBounds` and `sourceAudio` objects
/// `main` does not have. Builds from rounds 4 to 14 wrote them; this release reads them as `main` does.
private func addLegacyProvenance(to record: URL) throws {
    var text = try String(contentsOf: record, encoding: .utf8)
    try #require(text.hasSuffix("}"))
    text.removeLast()
    text += #","wallClockBounds":{"start":786283200,"duration":30},"#
        + #""sourceAudio":{"device":"dev","session":1,"epoch":"e1","firstPage":10,"firstPacket":0,"lastPage":12,"endPacket":30}}"#
    try Data(text.utf8).write(to: record)
}

/// A long Keeper-style transcript, about 4 KB saved, with wall-clock times from a page clock.
private func keeperWords(_ id: String, _ text: String, at start: Date, count: Int = 40) -> Transcript {
    Transcript(recordingID: id, recordingStart: start,
               segments: (0..<count).map {
                   TranscriptSegment(startOffset: Double($0) * 0.75, endOffset: Double($0) * 0.75 + 0.5,
                                     text: "\(text) \($0)", confidence: 0.9)
               },
               engine: .speechAnalyzer, localeIdentifier: "en_US")
}

/// Round 15, Codex blocker: a save, manual or automatic and with Keeper's wall-clock mapping, writes a
/// record that is `main`'s encoding of `main`'s six fields, with no provenance keys: the same length, keys and
/// values (`isMainsRecord`).
@Test func aSavedRecordIsWhatMainWrites() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let saved = try await store.save(keeperWords(id, "Bluebird", at: start),
                                     sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"),
                                     wallClockAt: { start.addingTimeInterval($0 + 0.5) }, unreadablePages: [])
    let bytes = try Data(contentsOf: file(containing: "Bluebird", in: directory))
    #expect(isMainsRecord(bytes, for: saved))
    let keys = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any]).keys
    #expect(Set(keys) == ["recordingID", "recordingStart", "segments", "engine", "localeIdentifier", "sourceRevision"])
    // The automatic queue writes the same.
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        TranscriptSegment(startOffset: 0, endOffset: 1, text: "Kestrel automatic words."),
    ])) { nil }
    let other = TranscriptionRecording(id: "dev:1:e1:20:0", start: start.addingTimeInterval(600), duration: 30,
                                       revision: "20:22:3", wallClockAt: { start.addingTimeInterval(600 + $0) },
                                       unreadablePages: [])
    try await queue.run([other], deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    let automatic = try #require(try await store.transcript(for: other.id))
    #expect(isMainsRecord(try Data(contentsOf: file(containing: "Kestrel", in: directory)), for: automatic))
}

/// Round 14 finding G1, now for records from earlier builds: one bit flipped in a key inside the
/// legacy provenance, including a control character (bit 6 of the `P` of `firstPage`) and invalid
/// UTF-8 (bit 7 of the `d` of `device`). As on `main`, those objects are never entered: the record
/// reads, B saves on the same day, and saving A again writes `main`'s bytes, the old keys gone.
@Test func legacyProvenanceIsIgnoredAsOnMain() async throws {
    for (key, offset, bit) in [("\"firstPage\"", 6, 6), ("\"device\"", 1, 7), ("\"session\"", 1, 5)] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let bluebird = "dev:1:e1:10:0"
        try await store.save(words(bluebird, "Bluebird synthetic words.", at: start),
                             sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
        let record = try file(containing: "Bluebird", in: directory)
        try addLegacyProvenance(to: record)
        var bytes = [UInt8](try Data(contentsOf: record))
        let pattern = Array(key.utf8)
        let at = try #require((0...(bytes.count - pattern.count)).first { Array(bytes[$0..<($0 + pattern.count)]) == pattern })
        bytes[at + offset] ^= UInt8(1 << bit)
        try Data(bytes).write(to: record)
        let main = try JSONDecoder().decode(MainTranscript.self, from: Data(bytes))
        let read = try #require(try await store.transcript(for: bluebird), "\(key)")
        #expect(MainTranscript(read) == main, "\(key)")
        try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
        #expect(try await store.search("Kestrel").map(\.recordingID) == ["dev:1:e1:20:0"], "\(key)")
        let again = try await store.save(read, sourceRevision: read.sourceRevision, wallClockAt: nil)
        #expect(isMainsRecord(try Data(contentsOf: record), for: again), "\(key)")
    }
}

/// Every single-bit flip inside a legacy record's `wallClockBounds` and `sourceAudio` objects reads
/// exactly as on `main`: refused where `main` refuses, else the same six fields. Nothing traps.
@Test func everySingleBitFlipInLegacyProvenanceReadsAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let record = try file(containing: "Bluebird", in: directory)
    try addLegacyProvenance(to: record)
    let original = try Data(contentsOf: record)
    let bytes = [UInt8](original)
    func object(_ field: String) throws -> Range<Int> {
        let key = Array("\"\(field)\":{".utf8)
        let at = try #require((0...(bytes.count - key.count)).first { Array(bytes[$0..<($0 + key.count)]) == key })
        let open = at + key.count - 1
        let close = try #require(bytes[open...].firstIndex(of: UInt8(ascii: "}")))
        return open..<(close + 1)
    }
    var flips = 0
    for field in ["wallClockBounds", "sourceAudio"] {
        for position in try object(field) {
            for bit in 0..<8 {
                var changed = bytes
                changed[position] ^= UInt8(1 << bit)
                let data = Data(changed)
                try data.write(to: record)
                let main = try? JSONDecoder().decode(MainTranscript.self, from: data)
                let head = (try? await store.transcript(for: id)).flatMap { $0 }.map { MainTranscript($0) }
                #expect(head == main, "\(field) byte \(position) bit \(bit)")
                flips += 1
            }
        }
    }
    #expect(flips > 800)
    try original.write(to: record)
    #expect(try await store.transcript(for: id).map { MainTranscript($0) }
                == (try JSONDecoder().decode(MainTranscript.self, from: original)))
}

/// Round 15, Codex item 10: a manual save of the same words and revision lands while the queue is
/// recognising. The saved record is unchanged, so, as on `main`, the queue saves its new words at once.
@Test func aManualReSaveOfTheSameTranscriptDuringRecognitionIsSavedOverAsOnMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let first = RecordingRevision(start: start, duration: 30, revision: "10:12:3")
    let original = try await store.save(words(id, "Old synthetic words.", at: start), sourceRevision: first,
                                        wallClockAt: { start.addingTimeInterval($0) }, unreadablePages: [])
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        TranscriptSegment(startOffset: 0, endOffset: 1, text: "New synthetic words."),
    ])) { nil }
    let grown = TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5",
                                       wallClockAt: { start.addingTimeInterval($0) }, unreadablePages: [])
    try await queue.run([grown], deadline: Date().addingTimeInterval(30)) { _ in
        try await store.save(original, sourceRevision: first, wallClockAt: { start.addingTimeInterval($0) }, unreadablePages: [])
        return URL(fileURLWithPath: "/synthetic.wav")
    }
    let saved = try #require(try await store.transcript(for: id))
    #expect(saved.segments.map(\.text) == ["New synthetic words."])
    #expect(saved.sourceRevision == grown.source)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

/// Round 16, Codex blocker: on a nearly full disk, at every budget from 24 to 48 KiB, a regrouping save
/// is refused before anything is written (`TranscriptSaveRefusal.notEnoughSpace`): the library is
/// byte for byte as it was and both recordings read and search, then and once space returns. With the
/// reserve lowered to nothing, the guard's own estimate (eight times the record plus the search
/// database) still refuses or saves whole: a save that goes ahead writes `main`'s record, and none is
/// left part-way. `main` itself (tcmain) throws after replacing the record at 24 to 32 KiB.
/// Runs only on a small file system named by `PENDANT_SMALL_DISK` (a tmpfs in the Linux harness).
private func aRegroupingOnANearlyFullDiskIsRefusedBeforeAnyWrite() async throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PENDANT_SMALL_DISK"]))
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0", other = "dev:1:e1:30:0"
    let full = RecordingRevision(start: start, duration: 60, revision: "10:20:11")
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    let mapping: @Sendable (TimeInterval) -> Date = { start.addingTimeInterval($0 + 0.25) }
    // With ample space the save writes `main`'s record.
    let reference = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: reference) }
    let referenceStore = try TranscriptStore(directory: reference, timeZone: .gmt)
    try await referenceStore.save(keeperWords(id, "Complete", at: start, count: 44), sourceRevision: full, wallClockAt: mapping)
    let expected = try await referenceStore.save(keeperWords(id, "Regrouped", at: start), sourceRevision: shorter,
                                                 wallClockAt: mapping, unreadablePages: [])
    #expect(isMainsRecord(try Data(contentsOf: file(containing: "Regrouped", in: reference)), for: expected))
    for reserve in [TranscriptStore.freeSpaceReserve, 0] {
        for budget in stride(from: 24_576, through: 49_152, by: 4_096) {
            let directory = root.appending(path: "library-\(budget)")
            let filler = root.appending(path: "filler")
            defer {
                try? FileManager.default.removeItem(at: filler)
                try? FileManager.default.removeItem(at: directory)
            }
            let store = try TranscriptStore(directory: directory, timeZone: .gmt)
            await store.useFreeSpace(reserve: 0)
            try await store.save(keeperWords(id, "Complete", at: start, count: 44), sourceRevision: full, wallClockAt: mapping)
            try await store.save(keeperWords(other, "Kestrel", at: start.addingTimeInterval(900)),
                                 sourceRevision: RecordingRevision(start: start.addingTimeInterval(900), duration: 30, revision: "30:32:3"),
                                 wallClockAt: { start.addingTimeInterval(900 + $0) })
            await store.useFreeSpace(reserve: reserve)
            try fill(root, leaving: budget, with: filler)
            let before = try everything(in: directory)
            let outcome: String
            do {
                _ = try await store.save(keeperWords(id, "Regrouped", at: start), sourceRevision: shorter,
                                         wallClockAt: mapping, unreadablePages: [])
                outcome = "saved"
            } catch TranscriptSaveRefusal.notEnoughSpace {
                outcome = "refused"
            } catch {
                outcome = "threw \(error)"
            }
            let after = try everything(in: directory)
            let record = try Data(contentsOf: file(containing: outcome == "saved" ? "Regrouped" : "Complete", in: directory))
            print("low disk: reserve \(reserve), budget \(budget), \(outcome), record \(record.count) bytes")
            if reserve > 0 { #expect(outcome == "refused", "budget \(budget)") }
            #expect(outcome == "refused" || outcome == "saved", "reserve \(reserve), budget \(budget): \(outcome)")
            if outcome == "refused" { #expect(after == before, "reserve \(reserve), budget \(budget)") }
            if outcome == "saved" { #expect(isMainsRecord(record, for: expected), "reserve \(reserve), budget \(budget)") }
            #expect(Set(try await store.search("Kestrel").map(\.recordingID)) == [other], "budget \(budget)")
            try? FileManager.default.removeItem(at: filler)
            let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
            #expect(try await reopened.search("Kestrel").map(\.recordingID).contains(other), "budget \(budget): \(outcome)")
            let words = try await reopened.transcript(for: id)?.segments.first?.text
            #expect(words == (outcome == "saved" ? "Regrouped 0" : "Complete 0"), "budget \(budget): \(outcome)")
        }
    }
}

/// The two tests on the small file system, one after the other: each fills it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PENDANT_SMALL_DISK"] != nil))
func aNearlyFullDiskNeverCostsARecording() async throws {
    try await aRegroupingOnANearlyFullDiskIsRefusedBeforeAnyWrite()
    try await aRefreshThenASaveOnANearlyFullDiskNeverCostsAnotherRecording()
    try await theDiskFillingDuringAWriteNeverCostsARecording()
}

/// Fills the file system holding `root` until `budget` bytes are free, with `filler`.
private func fill(_ root: URL, leaving budget: Int, with filler: URL) throws {
    let attributes = try FileManager.default.attributesOfFileSystem(forPath: root.path)
    let free = try #require((attributes[.systemFreeSize] as? NSNumber)?.int64Value)
    guard free > Int64(budget) else { return }
    _ = FileManager.default.createFile(atPath: filler.path, contents: nil)
    let handle = try FileHandle(forWritingTo: filler)
    defer { try? handle.close() }
    var remaining = free - Int64(budget)
    while remaining > 0 {
        let chunk = Int(min(remaining, 65_536))
        do { try handle.write(contentsOf: Data(count: chunk)) } catch { break }
        remaining -= Int64(chunk)
    }
}

// MARK: Round 16 review of PR #28 at 5be6cfb (Codex, Gemini). Every write is refused before it starts
// below the free-space margin; the damaged records are held in memory, never in the status file.

/// Free space a test sets, read by the store through `useFreeSpace`.
private final class FreeSpace: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64?
    init(_ value: Int64?) { self.value = value }
    var bytes: Int64? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    var reader: @Sendable (URL) -> Int64? { { [self] _ in bytes } }
}

/// Codex's scenario, round 16: a library holding a recording whose only copy is in the search database
/// (its record gone) and a recording whose record is damaged, with free space set by `fill` before an
/// idle refresh. The refresh writes nothing, the regrouping save of a third recording saves `main`'s
/// record or is refused before anything is written, and the SQLite-only recording is still found,
/// then and after reopening once space returns.
private func refreshThenSave(in directory: URL, reserve: Int64 = TranscriptStore.freeSpaceReserve,
                             fill: () throws -> Void, after: () throws -> Void) async throws -> String {
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let day = 86_400.0
    let id = "dev:1:e1:10:0", onlyInSQLite = "dev:1:e1:50:0", damaged = "dev:1:e1:70:0"
    let full = RecordingRevision(start: start, duration: 60, revision: "10:20:11")
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    let mapping: @Sendable (TimeInterval) -> Date = { start.addingTimeInterval($0 + 0.25) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    await store.useFreeSpace(reserve: 0)
    try await store.save(keeperWords(id, "Complete", at: start, count: 44), sourceRevision: full, wallClockAt: mapping)
    try await store.save(keeperWords(onlyInSQLite, "Osprey", at: start.addingTimeInterval(2 * day), count: 10))
    try FileManager.default.removeItem(at: file(containing: "Osprey", in: directory))
    let heron = RecordingRevision(start: start.addingTimeInterval(4 * day), duration: 30, revision: "70:72:3")
    try await store.save(keeperWords(damaged, "Heron", at: heron.start, count: 10), sourceRevision: heron, wallClockAt: nil)
    _ = try damage(file(containing: "Heron", in: directory))
    // A status file about the size of Codex's, from earlier runs.
    var status = AutoTranscriptionStatus()
    status.attempts = Dictionary(uniqueKeysWithValues: (0..<24).map {
        ("dev:1:e1:\(200 + $0):0", AutoTranscriptionStatus.Attempts(revision: RecordingRevision(
            start: start.addingTimeInterval(Double($0) * 60), duration: 30, revision: "\(200 + $0):\(202 + $0):3"), count: 3))
    })
    try await store.saveStatus(status)
    #expect(try await store.search("Osprey").map(\.recordingID).contains(onlyInSQLite))
    await store.useFreeSpace(reserve: reserve)
    try fill()
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [])) { nil }
    let before = try everything(in: directory)
    let recordings = [TranscriptionRecording(id: id, start: start, duration: 60, revision: "10:20:11", unreadablePages: []),
                      TranscriptionRecording(id: damaged, start: heron.start, duration: 50, revision: "70:74:5", unreadablePages: [])]
    #expect(try await queue.refresh(recordings) == 0)
    #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == [damaged])
    // Round 17: the status file is written when `main` writes it, with `main`'s count, which includes
    // the damaged Heron (tcmain: `mainRefreshThenSaveOnANearlyFullDisk`); the screen shows 0. Nothing
    // else is written.
    let statusName = "auto-transcription.json"
    let refreshed = try everything(in: directory)
    #expect(refreshed.filter { $0.key != statusName } == before.filter { $0.key != statusName })
    let written = try JSONDecoder().decode(AutoTranscriptionStatus.self, from: try #require(refreshed[statusName]))
    #expect(written.queuedCount == 1)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
    let outcome: String
    do {
        _ = try await store.save(keeperWords(id, "Regrouped", at: start), sourceRevision: shorter,
                                 wallClockAt: mapping, unreadablePages: [])
        outcome = "saved"
    } catch TranscriptSaveRefusal.notEnoughSpace {
        outcome = "refused"
    } catch {
        outcome = "threw \(error)"
    }
    #expect(outcome == "refused" || outcome == "saved", "\(outcome)")
    if outcome == "refused" { #expect(try everything(in: directory) == refreshed) }
    #expect(try await store.search("Osprey").map(\.recordingID).contains(onlyInSQLite), "\(outcome)")
    try after()
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    #expect(try await reopened.search("Osprey").map(\.recordingID).contains(onlyInSQLite), "\(outcome)")
    let words = try await reopened.transcript(for: id)?.segments.first?.text
    #expect(words == (outcome == "saved" ? "Regrouped 0" : "Complete 0"), "\(outcome)")
    let file = try Data(contentsOf: directory.appending(path: "auto-transcription.json"))
    #expect(file.range(of: Data("damagedRecordIDs".utf8)) == nil)
    return outcome
}

/// Round 16, Codex's exact scenario with ample space: the refresh writes nothing and the save writes
/// `main`'s record, and the SQLite-only recording is still found.
@Test func aRefreshThenASaveWithAmpleSpaceSavesAsMain() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(try await refreshThenSave(in: directory, fill: {}, after: {}) == "saved")
}

/// Round 16, Codex's exact scenario on a nearly full disk, the budget set before the refresh, at every
/// budget from 24 to 48 KiB: the save is refused before anything is written and the recording whose
/// only copy is in SQLite survives. With the reserve lowered to nothing, the save is refused or saves
/// whole, and that recording survives either way. Runs only on a small file system named by `PENDANT_SMALL_DISK`.
private func aRefreshThenASaveOnANearlyFullDiskNeverCostsAnotherRecording() async throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PENDANT_SMALL_DISK"]))
    for reserve in [TranscriptStore.freeSpaceReserve, 0] {
        for budget in stride(from: 24_576, through: 49_152, by: 4_096) {
            let directory = root.appending(path: "scenario-\(budget)")
            let filler = root.appending(path: "filler")
            defer {
                try? FileManager.default.removeItem(at: filler)
                try? FileManager.default.removeItem(at: directory)
            }
            let outcome = try await refreshThenSave(in: directory, reserve: reserve,
                                                    fill: { try fill(root, leaving: budget, with: filler) },
                                                    after: { try? FileManager.default.removeItem(at: filler) })
            print("refresh then save: reserve \(reserve), budget \(budget), \(outcome)")
            if reserve > 0 { #expect(outcome == "refused", "budget \(budget)") }
        }
    }
}

/// Round 16: below the margin a save, a summary save and a rebuild are each refused before anything is
/// written, and free space that cannot be read refuses too. Above it the save writes `main`'s record.
@Test func everyWriteBelowTheMarginIsRefusedBeforeItStarts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(keeperWords(id, "Complete", at: start), sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:20:11"),
                         wallClockAt: nil)
    try await store.save(words("dev:1:e1:30:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let shown = try await store.transcriptDay("2026-12-01")
    let space = FreeSpace(TranscriptStore.freeSpaceReserve)
    await store.useFreeSpace(reserve: TranscriptStore.freeSpaceReserve, available: space.reader)
    let regrouped = keeperWords(id, "Regrouped", at: start)
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    for free in [TranscriptStore.freeSpaceReserve, TranscriptStore.freeSpaceReserve + 4_096, nil, 0] as [Int64?] {
        space.bytes = free
        let before = try everything(in: directory)
        #expect(await !store.hasRoomToWrite() || free == TranscriptStore.freeSpaceReserve + 4_096, "\(String(describing: free))")
        await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) {
            try await store.save(regrouped, sourceRevision: shorter, wallClockAt: nil, unreadablePages: [])
        }
        await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.save(regrouped) }
        await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) {
            try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."), for: shown)
        }
        await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.rebuild() }
        #expect(try everything(in: directory) == before, "\(String(describing: free))")
        #expect(try await store.search("Kestrel").count == 1)
        #expect(try await store.transcript(for: id)?.segments.first?.text == "Complete 0")
    }
    space.bytes = 1 << 40
    #expect(await store.hasRoomToWrite())
    let saved = try await store.save(regrouped, sourceRevision: shorter, wallClockAt: nil, unreadablePages: [])
    #expect(isMainsRecord(try Data(contentsOf: file(containing: "Regrouped", in: directory)), for: saved))
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                        for: store.transcriptDay("2026-12-01")))
}

/// Round 16: a rebuild a read needs, with the projection stamp gone, does not start below the margin.
/// The stamp, the search database and every record stay exactly as they were; the read that needs it
/// throws, reads of a saved transcript still work, and once space returns the rebuild runs as on `main`.
@Test func aRebuildBelowTheMarginLeavesEverythingAsItWas() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:30:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    let before = try everything(in: directory)
    let space = FreeSpace(1_000)
    await store.useFreeSpace(reserve: TranscriptStore.freeSpaceReserve, available: space.reader)
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.search("Kestrel") }
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.daySnapshot("2026-12-01") }
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.rebuild() }
    #expect(try everything(in: directory) == before)
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Bluebird synthetic words.")
    #expect(try await store.snapshot(for: id)?.transcript.recordingID == id)
    space.bytes = 1 << 40
    #expect(try await store.search("Kestrel").count == 1)
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-projections").path))
}

/// Speech that lowers free space while it runs, so the save after it is refused.
private actor SpaceTakingSpeech: Transcriber {
    let space: FreeSpace
    var calls = 0
    var takeSpace = false
    init(_ space: FreeSpace) { self.space = space }
    func takeSpaceNextTime() { takeSpace = true }
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        calls += 1
        if takeSpace { space.bytes = 1_000; takeSpace = false }
        return .transcribed(Transcript(recordingID: recordingID, recordingStart: recordingStart,
                                       segments: [.init(startOffset: 0, endOffset: 1, text: "Synthetic words \(calls).")],
                                       engine: .speechAnalyzer, localeIdentifier: "en_US"))
    }
}

/// Round 16: below the margin the queue asks for no charging wake. `KeeperChargingRun.perform` asks
/// for one after a run only while `needsCharging()` is true, and after a failed run unless it is false;
/// both are mirrored here. A run below the margin does not start: no speech, no status write, no
/// attempt. Round 17 (Codex medium 1): a save refused part-way through a run for space uses no attempt;
/// the recording stays queued with the reason as the last failure, and no wake follows. Once space
/// returns the recording is transcribed and saved.
@Test func belowTheMarginTheQueueAsksForNoWakeAndARefusalUsesNoAttempt() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let space = FreeSpace(1 << 40)
    await store.useFreeSpace(reserve: TranscriptStore.freeSpaceReserve, available: space.reader)
    let speech = SpaceTakingSpeech(space)
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    let recordings = [TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    var wakes = 0
    func chargingRun() async {
        do {
            try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
        } catch {
            if (try? await queue.needsCharging()) != false { wakes += 1 }
            return
        }
        if (try? await queue.needsCharging()) == true { wakes += 1 }
    }
    #expect(try await queue.refresh(recordings) == 1)
    #expect(try await queue.needsCharging())

    space.bytes = 1_000
    #expect(try await !queue.needsCharging())
    let status = directory.appending(path: "auto-transcription.json")
    let before = try Data(contentsOf: status)
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) {
        try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    }
    await chargingRun()
    #expect(wakes == 0)
    #expect(await speech.calls == 0)
    #expect(try Data(contentsOf: status) == before)

    space.bytes = 1 << 40
    await speech.takeSpaceNextTime()
    await chargingRun()
    #expect(wakes == 0)
    #expect(await speech.calls == 1)
    var read = try await store.autoTranscriptionStatus()
    #expect(read.attempts?[id] == nil && read.queuedCount == 1)
    #expect(read.lastFailure == "\(id): \(TranscriptSaveRefusal.notEnoughSpace.localizedDescription)")
    #expect(try await store.transcript(for: id) == nil)

    space.bytes = 1 << 40
    #expect(try await queue.needsCharging())
    try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    read = try await store.autoTranscriptionStatus()
    #expect(read.queuedCount == 0 && read.lastFailure == nil)
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Synthetic words 2.")
}

/// Round 16, Codex: the damaged records are held in memory. The status file holds `main`'s fields only,
/// before and after a run, written only when `main`'s count changes; a refresh tells observers of the
/// damage it finds; a reopened store knows no damage until its queue looks again.
@Test func theDamagedRecordsAreHeldInMemoryAndTheStatusFileIsMains() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0", other = "dev:1:e1:30:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Healthy synthetic words.")])) { nil }
    let healthy = TranscriptionRecording(id: other, start: start.addingTimeInterval(2 * 86_400), duration: 30, revision: "30:32:3",
                                         unreadablePages: [])
    #expect(try await queue.refresh([healthy]) == 1)
    let statusFile = directory.appending(path: "auto-transcription.json")
    let written = try Data(contentsOf: statusFile)
    _ = try damage(file(containing: "Bluebird", in: directory))
    let grown = TranscriptionRecording(id: id, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])
    let notified = FreeSpace(0)
    let updates = await store.updates()
    let watcher = Task { for await _ in updates { notified.bytes = (notified.bytes ?? 0) + 1 } }
    defer { watcher.cancel() }
    // `updates()` yields once at once; the refresh must yield again.
    for _ in 0..<100 where notified.bytes == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(notified.bytes == 1)
    #expect(try await queue.refresh([grown, healthy]) == 1)
    #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == [id])
    // Round 17, Codex low: the file is written exactly when `main` writes it, with `main`'s count, which
    // includes the damaged recording; the count shown leaves it out. A refresh that changes neither
    // writes nothing.
    #expect(try JSONDecoder().decode(AutoTranscriptionStatus.self, from: Data(contentsOf: statusFile)).queuedCount == 2)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
    #expect(try Data(contentsOf: statusFile) != written)
    let rewritten = try Data(contentsOf: statusFile)
    #expect(try await queue.refresh([grown, healthy]) == 1)
    #expect(try Data(contentsOf: statusFile) == rewritten)
    for _ in 0..<100 where notified.bytes == 1 { try await Task.sleep(for: .milliseconds(20)) }
    #expect((notified.bytes ?? 0) >= 2)

    try await queue.run([grown, healthy], deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try await store.autoTranscriptionStatus().damagedRecordIDs == [id])
    let main: Set<String> = ["cursor", "attempts", "queuedCount", "lastRun", "engineUnavailableReason", "lastFailure"]
    let keys = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: statusFile)) as? [String: Any]).keys
    #expect(Set(keys).isSubset(of: main))

    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    #expect(try await reopened.autoTranscriptionStatus().damagedRecordIDs == nil)
    let again = AutoTranscriptionQueue(store: reopened, transcriber: FakeTranscriber(segments: [])) { nil }
    // `main`'s count is unchanged, so this refresh writes nothing; finding the damage still tells observers.
    let saved = try Data(contentsOf: statusFile)
    let seen = FreeSpace(0)
    let reopenedUpdates = await reopened.updates()
    let reopenedWatcher = Task { for await _ in reopenedUpdates { seen.bytes = (seen.bytes ?? 0) + 1 } }
    defer { reopenedWatcher.cancel() }
    for _ in 0..<100 where seen.bytes == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try await again.refresh([grown, healthy]) == 0)
    #expect(try await reopened.autoTranscriptionStatus().damagedRecordIDs == [id])
    #expect(try Data(contentsOf: statusFile) == saved)
    for _ in 0..<100 where seen.bytes == 1 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(seen.bytes == 2)
}

/// Round 16, Codex low: a saved file that names another recording says nothing about this recording's
/// pages, so it never keeps a "fuller" transcript; the save replaces it, as on `main`.
@Test func aRecordNamingAnotherRecordingNeverBlocksTheRealOne() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0", other = "dev:1:e1:10:5"
    let full = RecordingRevision(start: start, duration: 60, revision: "10:20:11")
    try await store.save(words(other, "Complete other words.", at: start), sourceRevision: full, wallClockAt: nil)
    try await store.save(words(id, "Wren synthetic words.", at: start), sourceRevision: full, wallClockAt: nil)
    let mine = try file(containing: "Wren", in: directory)
    try Data(contentsOf: file(containing: "Complete other", in: directory)).write(to: mine)
    let shorter = RecordingRevision(start: start, duration: 30, revision: "10:15:6")
    try await store.save(words(id, "Partial synthetic words.", at: start), sourceRevision: shorter, wallClockAt: nil,
                         unreadablePages: [16...16])
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Partial synthetic words.")
    // The same record under its own ID still keeps the fuller transcript.
    await #expect(throws: TranscriptSaveRefusal.fullerTranscriptKept) {
        try await store.save(words(other, "Partial other words.", at: start), sourceRevision: shorter, wallClockAt: nil,
                             unreadablePages: [16...16])
    }
}
