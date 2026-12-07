import Foundation
@testable import PendantTranscripts
import Testing

private actor QueueSpeech: Transcriber {
    var failed: Set<String> = []
    var busy: String?
    var calls: [String] = []
    let started = AsyncStream<String>.makeStream()
    func fail(_ id: String) { failed.insert(id) }
    func delay(_ id: String) { busy = id }
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        calls.append(recordingID)
        started.continuation.yield(recordingID)
        if failed.remove(recordingID) != nil { throw CocoaError(.fileReadUnknown) }
        if busy == recordingID {
            busy = nil
            try await Task.sleep(for: .seconds(60))
        }
        return .transcribed(Transcript(recordingID: recordingID, recordingStart: recordingStart,
                                       segments: [.init(startOffset: 0, endOffset: 1, text: "Synthetic \(calls.count)")],
                                       engine: .speechRecognizer, localeIdentifier: "en_US"))
    }
}

private func recording(_ id: String, _ time: Double, _ duration: Double = 1,
                       _ revision: String = "a") -> TranscriptionRecording {
    .init(id: id, start: Date(timeIntervalSince1970: time), duration: duration, revision: revision)
}

private let wave: @Sendable (String) async throws -> URL = { _ in URL(fileURLWithPath: "/synthetic.wav") }

@Test func cloudOnlyBacklogNeverExportsOrRequestsAChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let remote = TranscriptionRecording(id: "cloud", start: .distantPast, duration: 3, revision: "1", inICloudDrive: true)
    #expect(try await queue.refresh([remote]) == 0)
    #expect(try await !queue.needsCharging())
    try await queue.run([remote], deadline: .now + 30) { _ in
        Issue.record("Automatic transcription requested an iCloud recording")
        return try await wave("cloud")
    }
    #expect(await speech.calls.isEmpty)
    #expect(try await queue.refresh([remote, recording("local", 1)]) == 1)
    #expect(try await queue.needsCharging())
}

@Test func queueProcessesOldestFirstAndRetriesOnlyMissingOrChangedRevisions() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let original = [recording("latest", 3), recording("first", 1), recording("second", 2)]
    await speech.fail("first")
    try await queue.run(original, deadline: Date().addingTimeInterval(30), exportWAV: wave)
    #expect(await speech.calls == ["first", "second", "latest"])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
    #expect(try await store.autoTranscriptionStatus().lastFailure != nil)
    let revised = [recording("latest", 3), recording("first", 1), recording("second", 2, 3)]
    #expect(try await queue.pending(in: revised).map(\.id) == ["first", "second"])
    try await queue.run(revised, deadline: Date().addingTimeInterval(30), exportWAV: wave)
    #expect(await speech.calls == ["first", "second", "latest", "first", "second"])
    #expect(try await queue.pending(in: revised).isEmpty)
    #expect(try await queue.pending(in: [recording("second", 2, 3, "b")]).count == 1)
    let reopened = try TranscriptStore(directory: root)
    #expect(try await reopened.autoTranscriptionStatus().lastRun != nil)
    #expect(try await reopened.autoTranscriptionStatus().queuedCount == 0)
    #expect(try await reopened.transcript(for: "second")?.sourceRevision == revised[2].source)
}

@Test func queueSkipsExportWhenUnavailable() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech()) { "Local engine unavailable" }
    try await queue.run([recording("one", 1)], deadline: Date().addingTimeInterval(30)) { _ in
        Issue.record("Unavailable engine exported audio")
        return URL(fileURLWithPath: "/synthetic.wav")
    }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.engineUnavailableReason == "Local engine unavailable")
    #expect(status.queuedCount == 1)
}

@Test func expiredOldestRecordingRotatesBehindNewWorkAcrossRelaunch() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let work = [recording("old", 1), recording("new", 2)]
    let speech = QueueSpeech()
    await speech.delay("old")
    let first = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
    await #expect(throws: TranscriptionWorkError.deadlineReached) {
        try await first.run(work, deadline: .now + 1, exportWAV: wave)
    }
    let retry = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
    #expect(try await retry.pending(in: work).map(\.id) == ["new", "old"])
    try await retry.run(work, deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls == ["old", "new", "old"])
}

@Test func threeFailedAttemptsExhaustOnlyThatRevisionAndStopChargingRequests() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(#"{"queuedCount":1}"#.utf8).write(to: root.appending(path: "auto-transcription.json"))
    let speech = QueueSpeech()
    let work = [recording("bad", 1)]
    for attempt in 1...3 {
        let store = try TranscriptStore(directory: root)
        let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
        await speech.fail("bad")
        try await queue.run(work, deadline: .now + 30, exportWAV: wave)
        #expect(try await queue.needsCharging() == (attempt < 3))
    }
    let retry = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
    #expect(try await retry.refresh(work) == 0)
    try await retry.run(work, deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls.count == 3)
    let revised = [recording("bad", 1, 1, "b")]
    #expect(try await retry.refresh(revised) == 1)
    #expect(try await retry.needsCharging())
    try await retry.run(revised, deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls.count == 4)
    #expect(try await retry.pending(in: revised).isEmpty)
}

@Test func automaticSavePreservesConcurrentManualTranscription() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech()) { nil }
    let old = recording("shared", 1), grown = recording("shared", 1, 2)
    let manual = Transcript(recordingID: old.id, recordingStart: old.source.start,
                            segments: [.init(startOffset: 0, endOffset: 1, text: "Newest manual note")],
                            engine: .speechRecognizer, localeIdentifier: "en_US")
    try await store.save(manual)
    #expect(try await queue.pending(in: [old]).count == 1)
    try await queue.run([old], deadline: Date().addingTimeInterval(30)) { _ in
        try await store.save(manual, sourceRevision: grown.source, wallClockAt: nil)
        return URL(fileURLWithPath: "/synthetic.wav")
    }
    #expect(try await store.transcript(for: old.id)?.sourceRevision == grown.source)
    #expect(try await store.search("Newest manual note").count == 1)
    #expect(try await queue.refresh([grown]) == 0)
}

@Test func deadlineCancelsActiveWorkAndResumesAfterReopeningStore() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let work = [recording("a", 1), recording("b", 2)]
    try await queue.run([work[0]], deadline: Date().addingTimeInterval(30), exportWAV: wave)
    await speech.delay("b")
    await #expect(throws: TranscriptionWorkError.deadlineReached) {
        try await queue.run(work, deadline: Date().addingTimeInterval(2), exportWAV: wave)
    }
    #expect(await speech.calls == ["a", "b"])
    let reopened = try TranscriptStore(directory: root)
    #expect(try await reopened.transcript(for: "b") == nil)
    #expect(try await reopened.search("Synthetic 1").map(\.recordingID) == ["a"])
    let retry = AutoTranscriptionQueue(store: reopened, transcriber: speech) { nil }
    try await retry.run(work, deadline: Date().addingTimeInterval(30), exportWAV: wave)
    #expect(await speech.calls == ["a", "b", "b"])
    #expect(try await retry.pending(in: work).isEmpty)
}

@Test func externalExpirationPreservesPreviousRevisionOfGrowingRecording() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let old = recording("same", 1)
    let grown = recording("same", 1, 2)
    try await queue.run([old], deadline: Date().addingTimeInterval(30), exportWAV: wave)
    let previous = try await store.transcript(for: old.id)
    let stalled = QueueSpeech()
    await stalled.delay(old.id)
    let second = AutoTranscriptionQueue(store: store, transcriber: stalled) { nil }
    let run = Task { try await second.run([grown], deadline: Date().addingTimeInterval(30), exportWAV: wave) }
    for await _ in stalled.started.stream { break }
    run.cancel()
    await #expect(throws: CancellationError.self) { try await run.value }
    #expect(try await store.transcript(for: old.id) == previous)
    #expect(try await second.pending(in: [grown]).count == 1)
}

/// Round 6, Codex 4: a recording that a scan saw with fewer of its pages (one it could not read) is not
/// queued, so a complete transcript is never replaced by a partial one; a recording that grew is.
@Test func aRecordingSeenWithFewerPagesIsNotTranscribedAgain() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let whole = recording("dev:1:e1:10:0", 1, 6, "10:15:6")
    try await queue.run([whole], deadline: Date().addingTimeInterval(30), exportWAV: wave)
    #expect(await speech.calls == ["dev:1:e1:10:0"])
    #expect(try await queue.pending(in: [recording("dev:1:e1:10:0", 1, 3, "10:12:3")]).isEmpty)
    // A malformed revision (5 pages from 10 to 15) names no pages, so it is compared as any other form.
    #expect(try await queue.pending(in: [recording("dev:1:e1:10:0", 1, 6, "10:15:5")]).count == 1)
    #expect(try await queue.pending(in: [recording("dev:1:e1:10:0", 1, 7, "10:16:7")]).count == 1)
    // A revision in another form, or from another first page, is compared as before.
    #expect(try await queue.pending(in: [recording("dev:1:e1:10:0", 1, 6, "b")]).count == 1)
    #expect(!RecordingRevision(start: .distantPast, duration: 1, revision: "11:12:2")
        .coversFewerPages(than: RecordingRevision(start: .distantPast, duration: 1, revision: "10:15:6")))
}
