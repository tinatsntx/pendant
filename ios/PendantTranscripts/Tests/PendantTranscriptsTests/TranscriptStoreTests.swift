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
    // The page clock's bounds reach past start plus duration when pages have gaps.
    transcript.wallClockBounds = DateInterval(start: start, duration: 7_300)
    #expect(transcript.coveredSpan == DateInterval(start: start, end: start.addingTimeInterval(7_300)))
}

/// Codex P1-1: pages can have gaps, so audio can end later than the start plus its duration. The
/// fixture matches `RecordingClockTests.testWallClockSpanIncludesTheGapAcrossMidnight`: the last
/// words end 0.22 s before midnight, but the page clock puts the end of the audio 12.08 s after it.
/// The bounds are saved with the transcript, survive a reopen, and make the span reach Dec 2.
@Test func pageClockBoundsCoverAGapAcrossMidnight() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let iso = ISO8601DateFormatter()
    let start = try #require(iso.date(from: "2026-12-01T23:59:00Z"))
    let midnight = try #require(iso.date(from: "2026-12-02T00:00:00Z"))
    let bounds = DateInterval(start: start, end: midnight.addingTimeInterval(12.08))
    let transcript = Transcript(recordingID: "gap", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 59.78, text: "Words before the gap."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US")
    // Without bounds the transcript's own times end 0.22 s before midnight.
    var exactWithoutGap = transcript
    exactWithoutGap.wallClockBounds = DateInterval(start: start, duration: 59.78)
    #expect(exactWithoutGap.coveredSpan.end == midnight.addingTimeInterval(-0.22))

    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let saved = try await store.save(transcript, wallClockAt: { start.addingTimeInterval($0) }, wallClockSpan: bounds)
    #expect(saved.wallClockBounds == bounds)
    #expect(try await store.transcript(for: "gap")?.coveredSpan == bounds)
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    #expect(try await reopened.transcript(for: "gap")?.wallClockBounds == bounds)
    #expect(try await reopened.transcript(for: "gap")?.coveredSpan.contains(midnight.addingTimeInterval(12)) == true)

}

/// Codex P1-2: when the iPhone changes zone, the store names days in the new zone, so the day Keeper
/// shows, the passages it selects and the zone a day mark is stored with all agree.
@Test func theStoreFollowsANewTimeZone() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try TranscriptStore(directory: directory, timeZone: chicago)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-02T06:15:00Z"))
    try await store.save(Transcript(recordingID: "trip", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Late words."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let chicagoDay = try await store.transcriptDay("2026-12-02")
    #expect(chicagoDay.passages.map(\.text) == ["Late words."])
    // Codex round 3, A: the day carries the absolute interval its passages were grouped by.
    let iso = ISO8601DateFormatter()
    let chicagoStart = try #require(iso.date(from: "2026-12-02T06:00:00Z"))
    let chicagoEnd = try #require(iso.date(from: "2026-12-03T06:00:00Z"))
    #expect(chicagoDay.shown == DateInterval(start: chicagoStart, end: chicagoEnd))
    #expect(chicagoDay.timeZoneIdentifier == "America/Chicago")
    #expect(try await store.transcriptDay("2026-12-01").passages.isEmpty)
    try await store.setTimeZone(losAngeles)
    #expect(try await store.transcriptDay("2026-12-01").shown?.start == iso.date(from: "2026-12-01T08:00:00Z"))
    #expect(await store.timeZone.identifier == "America/Los_Angeles")
    #expect(try await store.transcriptDay("2026-12-01").passages.map(\.text) == ["Late words."])
    #expect(try await store.transcriptDay("2026-12-02").passages.isEmpty)
    // A store reopened in the new zone agrees, and setting the same zone again changes nothing.
    try await store.setTimeZone(losAngeles)
    let reopened = try TranscriptStore(directory: directory, timeZone: losAngeles)
    #expect(try await reopened.transcriptDay("2026-12-01").passages.map(\.text) == ["Late words."])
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

/// Gemini round 4, 6: a time-zone change that fails (a transcript file that cannot be read, here a
/// folder where a record should be: a storage error, unlike a damaged record, which is left out) keeps the
/// old zone, formatters and projection stamp: once the file is fixed, the store names days and writes
/// its stamp in the old zone, and a later call can still move it.
@Test func aFailedTimeZoneChangeKeepsTheOldZone() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try TranscriptStore(directory: directory, timeZone: chicago)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-02T06:15:00Z"))
    try await store.save(Transcript(recordingID: "trip", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Late words."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let bad = directory.appending(path: "recordings/unreadable.json", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) { try await store.setTimeZone(losAngeles) }
    #expect(await store.timeZone.identifier == "America/Chicago")
    try FileManager.default.removeItem(at: bad)
    try await expectChicagoListing(store, directory: directory)
    try await store.setTimeZone(losAngeles)
    #expect(try await store.transcriptDay("2026-12-01").passages.map(\.text) == ["Late words."])
}

/// The same for a change that is cancelled before its rebuild finishes.
@Test func aCancelledTimeZoneChangeKeepsTheOldZone() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try TranscriptStore(directory: directory, timeZone: chicago)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-02T06:15:00Z"))
    try await store.save(Transcript(recordingID: "trip", recordingStart: start, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Late words."),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let change = Task {
        while !Task.isCancelled { await Task.yield() }
        try await store.setTimeZone(losAngeles)
    }
    change.cancel()
    await #expect(throws: CancellationError.self) { try await change.value }
    #expect(await store.timeZone.identifier == "America/Chicago")
    try await expectChicagoListing(store, directory: directory)
}

private func expectChicagoListing(_ store: TranscriptStore, directory: URL) async throws {
    let iso = ISO8601DateFormatter()
    let day = try await store.transcriptDay("2026-12-02")
    #expect(day.passages.map(\.text) == ["Late words."])
    #expect(day.timeZoneIdentifier == "America/Chicago")
    let dayStart = try #require(iso.date(from: "2026-12-02T06:00:00Z"))
    let dayEnd = try #require(iso.date(from: "2026-12-03T06:00:00Z"))
    #expect(day.shown == DateInterval(start: dayStart, end: dayEnd))
    #expect(try await store.transcriptDay("2026-12-01").passages.isEmpty)
    let stamp = try Data(contentsOf: directory.appending(path: ".transcript-projections"))
    #expect(String(decoding: stamp, as: UTF8.self) == "3 America/Chicago")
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

/// Codex round 4, F: every transcript keeps the archive audio it was made from, through a reopen.
/// An older transcript without it gives what its ID and source revision say, its whole last page.
@Test func aTranscriptKeepsItsSourceAudio() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let audio = TranscriptAudioRange(device: "dev", session: 1, epoch: "e1", firstPage: 16, firstPacket: 37,
                                     lastPage: 20, endPacket: 12)
    let words = [TranscriptSegment(startOffset: 0, endOffset: 5, text: "Words.")]
    try await store.save(Transcript(recordingID: "dev:1:e1:16:37", recordingStart: start, segments: words,
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "16:20:5"),
                         wallClockAt: nil, sourceAudio: audio)
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    #expect(try await reopened.transcript(for: "dev:1:e1:16:37")?.sourceAudio == audio)
    #expect(try await reopened.transcript(for: "dev:1:e1:16:37")?.knownSourceAudio == audio)
    // Saved without it: the ID's position, the revision's last page, no end packet.
    try await store.save(Transcript(recordingID: "dev:1:e1:10:5", recordingStart: start, segments: words,
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:14:5"), wallClockAt: nil)
    let older = try await store.transcript(for: "dev:1:e1:10:5")
    #expect(older?.sourceAudio == nil)
    #expect(older?.knownSourceAudio == TranscriptAudioRange(device: "dev", session: 1, epoch: "e1", firstPage: 10,
                                                            firstPacket: 5, lastPage: 14, endPacket: nil))
    // A revision that does not start at the ID's page, or no revision at all, says nothing.
    try await store.save(Transcript(recordingID: "dev:1:e1:11:0", recordingStart: start, segments: words,
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:14:5"), wallClockAt: nil)
    #expect(try await store.transcript(for: "dev:1:e1:11:0")?.knownSourceAudio == nil)
    try await store.save(Transcript(recordingID: "dev:1:e1:12:0", recordingStart: start, segments: words,
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"))
    #expect(try await store.transcript(for: "dev:1:e1:12:0")?.knownSourceAudio == nil)
}

/// Round 5, Codex 5: a revision whose page count does not match its pages says nothing.
@Test func aRevisionWithAWrongPageCountSaysNothing() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let words = [TranscriptSegment(startOffset: 0, endOffset: 5, text: "Words.")]
    try await store.save(Transcript(recordingID: "dev:1:e1:10:0", recordingStart: start, segments: words,
                                    engine: .speechAnalyzer, localeIdentifier: "en_US"),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:14:3"), wallClockAt: nil)
    #expect(try await store.transcript(for: "dev:1:e1:10:0")?.knownSourceAudio == nil)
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

/// Round 5, Codex 8: an offset too large to show is refused on save, and a saved file holding one is
/// refused on read.
@Test func hugeOffsetsAreRefusedOnSaveAndOnRead() async throws {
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
    await #expect(throws: (any Error).self) { try await store.snapshot(for: "dev:1:e1:10:0") }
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
    await #expect(throws: (any Error).self) {
        try await store.save(words("dev:1:e1:10:0", "Second synthetic words.", at: start))
    }
    #expect(epoch.value > afterFirst)
    // The JSON, the authoritative copy, was replaced.
    #expect(try await store.snapshot(for: "dev:1:e1:10:0")?.transcript.segments.first?.text == "Second synthetic words.")
}

/// Codex minor 8: a transcript saved before Keeper refused huge offsets no longer blocks the rebuild. Its
/// JSON stays as it is, it is left out of the index and exports, the rest is rebuilt, and the stamp is set.
@Test func aRebuildLeavesAMalformedTranscriptOutAndIndexesTheRest() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let records = directory.appending(path: "recordings", directoryHint: .isDirectory)
    var damaged: URL?
    for file in try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil) {
        let text = try String(contentsOf: file, encoding: .utf8)
        guard text.contains("Bluebird") else { continue }
        try Data(text.replacingOccurrences(of: #""endOffset":5"#, with: #""endOffset":1e300"#).utf8).write(to: file)
        damaged = file
    }
    let file = try #require(damaged)
    let before = try Data(contentsOf: file)
    try await store.rebuild()
    #expect(await store.recordsLeftOut == 1)
    #expect(try Data(contentsOf: file) == before)
    #expect(try await store.search("Kestrel").map(\.recordingID) == ["dev:1:e1:20:0"])
    #expect(try await store.search("Bluebird").isEmpty)
    let day = try await store.daySnapshot("2026-12-01")
    #expect(Set(day.transcripts.keys) == ["dev:1:e1:20:0"])
    #expect(day.day.passages.map(\.recordingID) == ["dev:1:e1:20:0"])
    #expect(try await store.searchMatches("Bluebird").isEmpty)
    // The stamp is set, so the next read does not rebuild again.
    let stamp = directory.appending(path: ".transcript-projections")
    #expect(FileManager.default.fileExists(atPath: stamp.path))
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
/// the fuller transcript stays. A clean read of a genuinely shorter recording may replace it, and the
/// fuller file is kept.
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
    #expect(try await store.replacedTranscripts().isEmpty)
    // A problem only outside the saved range: a confirmed regrouping. Saved, and the fuller file kept.
    try await store.save(words(id, "Regrouped.", at: start), sourceRevision: shorter, wallClockAt: nil, unreadablePages: [30...31])
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Regrouped.")
    let kept = try await store.replacedTranscripts()
    #expect(kept.count == 1)
    #expect(try String(contentsOf: kept[0], encoding: .utf8).contains("Complete synthetic words."))
    // A longer or equal read replaces without keeping anything.
    try await store.save(words(id, "Grown.", at: start), sourceRevision: full, wallClockAt: nil, unreadablePages: nil)
    #expect(try await store.replacedTranscripts().count == 1)
}

/// Round 7, Codex major 4 and Gemini G3: a malformed saved revision never blocks transcribing again;
/// an incomplete read keeps the old transcript; a confirmed regrouping is queued and replaces it,
/// keeping the fuller file.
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
    let kept = try await store.replacedTranscripts()
    // Only the fuller transcript is kept: the malformed revision named no pages, so the complete one
    // that replaced it was not from fewer.
    #expect(kept.count == 1)
    #expect(try kept.map { try String(contentsOf: $0, encoding: .utf8) }.contains { $0.contains("Complete synthetic words.") })
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

/// Round 7, Codex major 6 and Gemini G5: a record that cannot be decoded (truncated, or a missing
/// field) is left out of the rebuild and counted, its JSON kept; the rest is indexed. Automatic
/// transcription skips it without a failure, so it is never retried in a loop; transcribing it by hand
/// keeps the damaged file before saving.
@Test func aDamagedRecordIsLeftOutCountedAndNeverRetried() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    try await store.save(words("dev:1:e1:30:0", "Heron synthetic words.", at: start.addingTimeInterval(1200)))
    let truncated = try file(containing: "Bluebird", in: directory)
    let truncatedBytes = Data(try Data(contentsOf: truncated).prefix(40))
    try truncatedBytes.write(to: truncated)
    let missingField = try file(containing: "Heron", in: directory)
    let missingBytes = Data(#"{"recordingID":"dev:1:e1:30:0"}"#.utf8)
    try missingBytes.write(to: missingField)
    try await store.rebuild()
    #expect(await store.recordsLeftOut == 2)
    #expect(try Data(contentsOf: truncated) == truncatedBytes && Data(contentsOf: missingField) == missingBytes)
    #expect(try await store.search("Kestrel").count == 1)
    #expect(try await store.search("Bluebird").isEmpty)
    #expect(try await store.transcriptDay("2026-12-01").passages.map(\.text) == ["Kestrel synthetic words."])

    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let damaged = [TranscriptionRecording(id: "dev:1:e1:10:0", start: start, duration: 30, revision: "10:12:3", unreadablePages: []),
                   TranscriptionRecording(id: "dev:1:e1:30:0", start: start, duration: 30, revision: "30:31:2", unreadablePages: [])]
    #expect(try await queue.refresh(damaged) == 0)
    try await queue.run(damaged, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.lastFailure == nil && status.queuedCount == 0)
    #expect(try Data(contentsOf: truncated) == truncatedBytes)
    // By hand: saved, and the damaged file kept.
    try await store.save(words("dev:1:e1:10:0", "Retranscribed by hand.", at: start))
    #expect(try await store.transcript(for: "dev:1:e1:10:0")?.segments.first?.text == "Retranscribed by hand.")
    #expect(try await store.replacedTranscripts().map { try Data(contentsOf: $0) } == [truncatedBytes])
}


/// Review at 712fd00, Codex blocker 2: a rebuild that leaves out a damaged record never deletes or
/// rewrites a day's Markdown, the last readable copy of its words, without keeping it first.
@Test func aRebuildKeepsTheLastReadableCopyOfADamagedRecordsWords() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    // Alone on its day, and sharing a day with a readable record.
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(86_400)))
    try await store.save(words("dev:1:e1:30:0", "Wren synthetic words.", at: start.addingTimeInterval(86_400 + 600)))
    for name in ["Bluebird", "Wren"] {
        let record = try file(containing: name, in: directory)
        try Data(try Data(contentsOf: record).prefix(40)).write(to: record)
    }
    try await store.rebuild()
    #expect(await store.recordsLeftOut == 2)
    let exports = directory.appending(path: "transcripts", directoryHint: .isDirectory)
    // The day whose only record is damaged keeps its export.
    #expect(try String(contentsOf: exports.appending(path: "2026-12-01.md"), encoding: .utf8).contains("Bluebird"))
    // The shared day is rewritten without the damaged words, which are kept first.
    #expect(try !String(contentsOf: exports.appending(path: "2026-12-02.md"), encoding: .utf8).contains("Wren"))
    let kept = try await store.replacedMarkdown().map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(kept.contains { $0.contains("Bluebird") } && kept.contains { $0.contains("Wren") })
    // Kept once per set of damaged records: later rebuilds, a time-zone change included, keep nothing more.
    try await store.rebuild()
    try await store.setTimeZone(TimeZone(identifier: "Asia/Tokyo")!)
    #expect(try await store.replacedMarkdown().count == kept.count)
}

/// A record damaged after the index was built is still listed in it: a save to its day keeps the
/// export before rewriting it, and automatic transcription skips the record (Codex G5).
@Test func aRecordDamagedAfterIndexingIsKeptAndSkipped() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    let record = try file(containing: "Bluebird", in: directory)
    let damagedBytes = Data(try Data(contentsOf: record).prefix(40))
    try damagedBytes.write(to: record)

    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let damaged = [TranscriptionRecording(id: "dev:1:e1:10:0", start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    #expect(try await queue.pending(in: damaged).isEmpty)
    try await queue.run(damaged, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try Data(contentsOf: record) == damagedBytes)

    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let kept = try await store.replacedMarkdown().map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(kept.count == 1 && kept[0].contains("Bluebird"))
}

/// Review at c61f5d4, Codex blocker 2: a record damaged after the queue selected it is read as
/// damaged, not missing, whether the damage lands before the queue reads it for the commit (here,
/// while the queue checks the engine) or during recognition. Automatic transcription skips it and
/// reports it; its JSON and the day's Markdown keep the original words.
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
        #expect(try await store.replacedTranscripts().isEmpty, "\(moment)")
    }
}

/// A manual Transcribe over a damaged record keeps the damaged JSON and the Markdown of its day before
/// writing anything.
@Test func aManualSaveOverADamagedRecordKeepsItsMarkdownFirst() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start))
    let record = try file(containing: "Bluebird", in: directory)
    let damagedBytes = Data(try Data(contentsOf: record).prefix(40))
    try damagedBytes.write(to: record)
    try await store.save(words(id, "Retranscribed by hand.", at: start))
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Retranscribed by hand.")
    #expect(try await store.replacedTranscripts().map { try Data(contentsOf: $0) } == [damagedBytes])
    let kept = try await store.replacedMarkdown().map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(kept.count == 1 && kept[0].contains("Bluebird"))
}

/// Codex 4: one recovery copy per damaged record per day, the first, however often the day is saved.
@Test func tenSavesOnADamagedDayKeepOneCopy() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
    try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
    let record = try file(containing: "Bluebird", in: directory)
    try Data(try Data(contentsOf: record).prefix(40)).write(to: record)
    for attempt in 1...10 {
        try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words, take \(attempt).", at: start.addingTimeInterval(600)))
    }
    let kept = try await store.replacedMarkdown().map { try String(contentsOf: $0, encoding: .utf8) }
    #expect(kept.count == 1 && kept[0].contains("Bluebird") && kept[0].contains("Kestrel synthetic words."))
}
