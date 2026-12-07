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
/// folder where a record should be: a storage error; a damaged record stops it too) keeps the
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

/// Every file under `directory`, by path relative to it, with its bytes.
private func files(in directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for path in FileManager.default.subpaths(atPath: directory.path) ?? [] {
        var isDirectory: ObjCBool = false
        let url = directory.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
        result[path] = try Data(contentsOf: url)
    }
    return result
}

/// Whether these words survive in a transcript record, an export or a summary somewhere under
/// `directory` (the search index is not counted).
private func survives(_ text: String, in directory: URL) throws -> Bool {
    try files(in: directory).contains { path, data in
        !path.contains("transcript-search") && String(decoding: data, as: UTF8.self).contains(text)
    }
}

private func damage(_ record: URL) throws -> Data {
    let bytes = Data(try Data(contentsOf: record).prefix(40))
    try bytes.write(to: record)
    return bytes
}

/// Review at a32728c: a rebuild that finds a damaged record (truncated, a missing field, or an offset
/// Keeper now refuses) changes nothing. Every file in the store, the index, exports, summaries and the
/// projection stamp included, is byte-identical after the rebuild and a time-zone change, which is
/// refused and keeps the old zone; and, once projections are out of date, after reads, which use the
/// index the last save left.
@Test func aRebuildWithADamagedRecordChangesNothing() async throws {
    enum Kind: CaseIterable { case truncated, missingField, malformedOffset }
    for kind in Kind.allCases {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        try await store.save(words("dev:1:e1:10:0", "Bluebird synthetic words.", at: start))
        try await store.save(words("dev:1:e1:20:0", "Kestrel synthetic words.", at: start.addingTimeInterval(600)))
        try await store.save(words("dev:1:e1:30:0", "Wren synthetic words.", at: start.addingTimeInterval(86_400)))
        #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                            for: store.transcriptDay("2026-12-01")))
        let record = try file(containing: "Bluebird", in: directory)
        switch kind {
        case .truncated: _ = try damage(record)
        case .missingField: try Data(#"{"recordingID":"dev:1:e1:10:0"}"#.utf8).write(to: record)
        case .malformedOffset:
            let text = try String(contentsOf: record, encoding: .utf8)
            try Data(text.replacingOccurrences(of: #""endOffset":5"#, with: #""endOffset":1e300"#).utf8).write(to: record)
        }
        let before = try files(in: directory)
        await #expect(throws: TranscriptDamage(records: [record.lastPathComponent])) { try await store.rebuild() }
        await #expect(throws: TranscriptDamage.self) { try await store.setTimeZone(TimeZone(identifier: "Asia/Tokyo")!) }
        #expect(await store.timeZone.identifier == "GMT", "\(kind)")
        #expect(try files(in: directory) == before, "\(kind)")
        #expect(await store.damagedRecordFiles == [record.lastPathComponent], "\(kind)")

        // As after an interrupted save: reads use the index as it is, and rebuild nothing.
        try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
        let interrupted = try files(in: directory)
        #expect(try await store.search("Kestrel").map(\.recordingID) == ["dev:1:e1:20:0"], "\(kind)")
        #expect(try await store.transcriptDay("2026-12-02").passages.map(\.text) == ["Wren synthetic words."], "\(kind)")
        #expect(try await store.searchMatches("Bluebird").isEmpty, "\(kind)")
        #expect(try files(in: directory) == interrupted, "\(kind)")
    }
    #expect(TranscriptDamage(records: []).localizedDescription
        == "A transcript file is damaged, so Keeper left all transcripts as they were. Search may be out of date.")
}

/// Review at a32728c, Codex finding 1: damage, a manual Transcribe with new words, damage again, an
/// automatic rebuild, and again, with the repaired record on its old day or moved to another each
/// time. Every version of the words survives on disk: each manual repair copies first into a folder of
/// its own, and a rebuild that finds damage changes nothing.
@Test func repeatedDamageNeverLosesAVersionOfTheWords() async throws {
    for moved in [false, true] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, timeZone: .gmt)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
        let id = "dev:1:e1:10:0"
        let versions = ["Bluebird first words.", "Bluebird second words.", "Bluebird third words."]
        try await store.save(words(id, versions[0], at: start))
        try await store.save(words("dev:1:e1:20:0", "Kestrel shared words.", at: start.addingTimeInterval(600)))
        let record = try file(containing: "Bluebird", in: directory)
        let stamp = directory.appending(path: ".transcript-projections")
        func automaticRebuild() async throws {
            try? FileManager.default.removeItem(at: stamp)
            await #expect(throws: TranscriptDamage.self) { try await store.rebuild() }
            _ = try await store.search("Kestrel")
            _ = try await store.daysNeedingSummary()
        }
        for (step, version) in versions.enumerated() {
            if step > 0 {
                let day = start.addingTimeInterval(moved ? Double(step) * 86_400 : 0)
                try await store.save(words(id, version, at: day))
            }
            _ = try damage(record)
            try await automaticRebuild()
        }
        for version in versions { #expect(try survives(version, in: directory), "\(version), moved: \(moved)") }
        #expect(try survives("Kestrel shared words.", in: directory))
        #expect(try await store.recoveryFolders().count == 2, "moved: \(moved)")
    }
}

/// Review at a32728c, Codex finding 2: a summary save interrupted after its JSON was committed and
/// before the Markdown, then the other of the day's two records damaged. Neither the rebuild, a summary
/// save nor automatic transcription deletes or rewrites the committed summary or the day's export;
/// a manual save copies both first.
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
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic committed summary."),
                                        for: store.transcriptDay(day)))
    let summaryFile = directory.appending(path: "summaries/\(day).json")
    let committed = try Data(contentsOf: summaryFile)
    // Interrupted after the summary JSON: the export not yet rewritten, the stamp not yet written.
    try beforeSummary.write(to: export)
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    _ = try damage(file(containing: "Kestrel", in: directory))

    await #expect(throws: TranscriptDamage.self) { try await store.rebuild() }
    let shown = try await store.transcriptDay(day)
    #expect(try await !store.saveSummary(DailySummary(engine: .extractive, text: "Without Kestrel."), for: shown))
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let grown = [TranscriptionRecording(id: bluebird, start: start, duration: 50, revision: "10:14:5", unreadablePages: [])]
    try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try Data(contentsOf: summaryFile) == committed)
    #expect(try Data(contentsOf: export) == beforeSummary)
    #expect(try await store.transcript(for: bluebird)?.segments.first?.text == "Bluebird morning words.")
    let status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == ["dev:1:e1:20:0"] && status.lastFailure == nil && status.queuedCount == 0)

    // By hand: the summary and the export are copied before the day is rewritten.
    try await store.save(words(bluebird, "Bluebird by hand.", at: start))
    let folder = try #require(try await store.recoveryFolders().first)
    #expect(try Data(contentsOf: folder.appending(path: "summaries/\(day).json")) == committed)
    #expect(try Data(contentsOf: folder.appending(path: "transcripts/\(day).md")) == beforeSummary)
}

/// Review at a32728c, Codex finding 4: a damaged record whose recording has not changed is reported
/// too. The damage check covers every recording, apart from the revision filter.
@Test func aDamagedRecordIsReportedWhateverItsRevision() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:12:3"), wallClockAt: nil)
    let damagedBytes = try damage(file(containing: "Bluebird", in: directory))
    let record = try #require(try FileManager.default.contentsOfDirectory(
        at: directory.appending(path: "recordings"), includingPropertiesForKeys: nil).first)
    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Retranscribed.")])) { nil }
    let unchanged = [TranscriptionRecording(id: id, start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    #expect(try await queue.refresh(unchanged) == 0)
    try await queue.run(unchanged, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == [id] && status.lastFailure == nil && status.queuedCount == 0)
    #expect(try Data(contentsOf: record) == damagedBytes)
}

/// A record damaged after the index was built is still listed on its day. Automatic work never
/// rewrites that day: another recording's transcript landing on it is not saved and the damaged record
/// is reported; summary generation leaves the day out, and a summary save is refused. A manual save to
/// the day copies the damaged record and the day's export first; a save to another day copies nothing.
@Test func aDayListingADamagedRecordIsNeverRewrittenAutomatically() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let day = "2026-12-01"
    let bluebird = "dev:1:e1:10:0"
    let kestrel = "dev:1:e1:20:0"
    try await store.save(words(bluebird, "Bluebird synthetic words.", at: start))
    try await store.save(words(kestrel, "Kestrel synthetic words.", at: start.addingTimeInterval(600)),
                         sourceRevision: RecordingRevision(start: start.addingTimeInterval(600), duration: 30, revision: "20:22:3"),
                         wallClockAt: nil)
    let record = try file(containing: "Bluebird", in: directory)
    let damagedBytes = try damage(record)
    let export = directory.appending(path: "transcripts/\(day).md")
    let exportBytes = try Data(contentsOf: export)

    let queue = AutoTranscriptionQueue(store: store, transcriber: FakeTranscriber(segments: [
        .init(startOffset: 0, endOffset: 1, text: "Kestrel retranscribed.")])) { nil }
    let grown = [TranscriptionRecording(id: kestrel, start: start.addingTimeInterval(600), duration: 50, revision: "20:24:5",
                                        unreadablePages: [])]
    try await queue.run(grown, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try Data(contentsOf: export) == exportBytes)
    #expect(try await store.transcript(for: kestrel)?.segments.first?.text == "Kestrel synthetic words.")
    let status = try await store.autoTranscriptionStatus()
    #expect(status.damagedRecordIDs == [bluebird] && status.lastFailure == nil && status.queuedCount == 0)
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try await !store.saveSummary(DailySummary(engine: .extractive, text: "Without Bluebird."),
                                         for: store.transcriptDay(day)))
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "summaries/\(day).json").path))
    #expect(try Data(contentsOf: export) == exportBytes)
    #expect(try await store.recoveryFolders().isEmpty)

    try await store.save(words(kestrel, "Kestrel by hand.", at: start.addingTimeInterval(600)))
    let folders = try await store.recoveryFolders()
    try #require(folders.count == 1)
    #expect(try Data(contentsOf: folders[0].appending(path: "recordings/" + record.lastPathComponent)) == damagedBytes)
    #expect(try Data(contentsOf: folders[0].appending(path: "transcripts/\(day).md")) == exportBytes)
    try await store.save(words("dev:1:e1:30:0", "Wren next day.", at: start.addingTimeInterval(86_400)))
    #expect(try await store.recoveryFolders().count == 1)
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
        #expect(try await store.recoveryFolders().isEmpty, "\(moment)")
    }
}

/// Review at a32728c: a manual Transcribe over a damaged record first copies the damaged JSON, and the
/// export and summary of every day the index lists it on, into a new folder named for the time and the
/// record. Each repair gets a folder of its own; nothing is compared or reused.
@Test func aManualSaveOverADamagedRecordCopiesEverythingFirst() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z"))
    let day = "2026-12-01"
    let id = "dev:1:e1:10:0"
    try await store.save(words(id, "Bluebird synthetic words.", at: start))
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic day note."),
                                        for: store.transcriptDay(day)))
    let record = try file(containing: "Bluebird", in: directory)
    let exportBytes = try Data(contentsOf: directory.appending(path: "transcripts/\(day).md"))
    let summaryBytes = try Data(contentsOf: directory.appending(path: "summaries/\(day).json"))
    let damagedBytes = try damage(record)
    try await store.save(words(id, "Retranscribed by hand.", at: start))
    #expect(try await store.transcript(for: id)?.segments.first?.text == "Retranscribed by hand.")
    let folders = try await store.recoveryFolders()
    try #require(folders.count == 1)
    let stem = record.deletingPathExtension().lastPathComponent
    #expect(folders[0].lastPathComponent.wholeMatch(of: /[0-9]{8}T[0-9]{6}\.[0-9]{3}Z-[0-9a-f]{64}(-.+)?/) != nil)
    #expect(folders[0].lastPathComponent.contains(stem))
    #expect(try Data(contentsOf: folders[0].appending(path: "recordings/" + record.lastPathComponent)) == damagedBytes)
    #expect(try Data(contentsOf: folders[0].appending(path: "transcripts/\(day).md")) == exportBytes)
    #expect(try Data(contentsOf: folders[0].appending(path: "summaries/\(day).json")) == summaryBytes)
    #expect(try await store.replacedTranscripts().isEmpty)
    // Damaged and repaired again: a second folder, holding the second version.
    _ = try damage(record)
    try await store.save(words(id, "Repaired again.", at: start))
    let again = try await store.recoveryFolders()
    try #require(again.count == 2)
    #expect(try String(contentsOf: again[1].appending(path: "transcripts/\(day).md"), encoding: .utf8).contains("Retranscribed by hand."))
}

/// A record damaged while a save runs, after the save's own check (here, at its write): the day the
/// save would rewrite lists it, so that day's export is left as it is (`writeMarkdown`), and the save
/// throws `TranscriptDamage` once its own record is written.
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
    await #expect(throws: TranscriptDamage(records: ["dev:1:e1:20:0"])) {
        try await store.save(words("dev:1:e1:10:0", "Bluebird again.", at: start))
    }
    #expect(try Data(contentsOf: export) == exportBytes)
    #expect(try survives("Kestrel synthetic words.", in: directory))
    #expect(try await store.transcript(for: "dev:1:e1:10:0")?.segments.first?.text == "Bluebird again.")
}
