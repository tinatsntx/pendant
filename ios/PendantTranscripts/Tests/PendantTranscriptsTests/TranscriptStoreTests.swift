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

/// Phase 2b: Keeper applies a Private day to every recording whose transcript has text on it.
@Test func daysForRecordingsCoverMidnightAndSkipUnknown() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let late = try #require(ISO8601DateFormatter().date(from: "2026-12-01T23:59:00Z"))
    try await store.save(Transcript(recordingID: "night", recordingStart: late, segments: [
        TranscriptSegment(startOffset: 0, endOffset: 30, text: "Before midnight."),
        TranscriptSegment(startOffset: 120, endOffset: 150, text: "After midnight."),
        TranscriptSegment(startOffset: 90_000, endOffset: 90_010, text: "   "),
    ], engine: .speechAnalyzer, localeIdentifier: "en_US"))
    let days = try await store.days(for: ["night", "missing"])
    #expect(days == ["night": ["2026-12-01", "2026-12-02"]])
}
