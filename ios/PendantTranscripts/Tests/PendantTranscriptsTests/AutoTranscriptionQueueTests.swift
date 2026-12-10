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

private actor LanguageGate {
    var blocked: [String: String]
    var exports: [String] = []
    init(_ blocked: [String: String]) { self.blocked = blocked }
    func reasons(for ids: [String]) -> [String: String] { blocked.filter { ids.contains($0.key) } }
    func unblock() { blocked = [:] }
    func exported(_ id: String) -> URL {
        exports.append(id)
        return URL(fileURLWithPath: "/synthetic.wav")
    }
}

@Test func aRecordingWhoseLanguageHasNoEngineIsSkippedBeforeExportWithoutUsingAnAttempt() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let gate = LanguageGate(["spanish": "No on-device Spanish speech engine is installed (es_US)."])
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech,
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let reason = "No on-device Spanish speech engine is installed (es_US)."
    let work = [recording("spanish", 1), recording("english", 2)]
    // The English recording after the blocked Spanish one is still transcribed in the same run.
    try await queue.run(work, deadline: .now + 30) { await gate.exported($0) }
    var status = try await store.autoTranscriptionStatus()
    #expect(status.engineUnavailableReason == nil)
    #expect(status.lastFailure == "spanish: " + reason)
    #expect(status.queuedCount == 1)
    // Only the blocked recording is left, so later runs end early; more runs than the attempt limit,
    // and the recording is never charged or exported.
    for _ in 1...3 {
        try await queue.run(work, deadline: .now + 30) { await gate.exported($0) }
        status = try await store.autoTranscriptionStatus()
        #expect(status.engineUnavailableReason == reason)
        #expect(status.queuedCount == 1)
        #expect(status.attempts?["spanish"] == nil)
    }
    #expect(await gate.exports == ["english"])
    #expect(await speech.calls == ["english"])
    #expect(try await queue.pending(in: work).map(\.id) == ["spanish"])

    await gate.unblock()
    try await queue.run(work, deadline: .now + 30) { await gate.exported($0) }
    #expect(await gate.exports == ["english", "spanish"])
    #expect(try await queue.pending(in: work).isEmpty)
    #expect(try await store.autoTranscriptionStatus().lastFailure == nil)
}

@Test func whenNoPendingRecordingCanBeServedTheRunEndsWithEveryDistinctReason() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let gate = LanguageGate(["a": "No Spanish engine.", "b": "No English engine.", "c": "No Spanish engine."])
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech(),
                                       blockedRecordings: { await gate.reasons(for: $0) })
    try await queue.run([recording("a", 1), recording("b", 2), recording("c", 3)], deadline: .now + 30) { id in
        Issue.record("Blocked recording \(id) was exported")
        return await gate.exported(id)
    }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.engineUnavailableReason == "No Spanish engine. No English engine.")
    #expect(status.queuedCount == 3)
    #expect(status.attempts == nil)
}

@Test func aQueueHeldOnlyByBlockedRecordingsAsksForNoChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = LanguageGate(["spanish": "No Spanish engine."])
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: QueueSpeech(),
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let spanish = [recording("spanish", 1)]
    #expect(try await queue.refresh(spanish) == 1)
    #expect(try await !queue.needsCharging())
    try await queue.run(spanish, deadline: .now + 30) { await gate.exported($0) }
    #expect(try await !queue.needsCharging())
    #expect(await gate.exports.isEmpty)

    // A relaunched process has not checked engines yet, so it asks for one wake to find out.
    let relaunched = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: QueueSpeech(),
                                            blockedRecordings: { await gate.reasons(for: $0) })
    #expect(try await relaunched.needsCharging())
    #expect(try await relaunched.refresh(spanish) == 1)
    #expect(try await !relaunched.needsCharging())

    // New servable work, or the blocked language becoming available, asks again on the next refresh.
    #expect(try await queue.refresh(spanish + [recording("english", 2)]) == 2)
    #expect(try await queue.needsCharging())
    #expect(try await queue.refresh(spanish) == 1)
    #expect(try await !queue.needsCharging())
    await gate.unblock()
    #expect(try await queue.refresh(spanish) == 1)
    #expect(try await queue.needsCharging())
}

@Test func automaticLanguageChecksRunOncePerDistinctLanguage() async throws {
    let spanish = TranscriptionLocale(locale: Locale(identifier: "es_US"), allowsEnglishFallback: false)
    let english = TranscriptionLocale(locale: Locale(identifier: "en_US"), allowsEnglishFallback: false)
    var checks: [TranscriptionLocale] = []
    // English is available (a nil reason); repeating it locks in that nil results are remembered too.
    let blocked = try await OnDeviceTranscriber.blockedRecordings(
        ["one", "two", "three", "four"], language: { $0 == "two" || $0 == "four" ? english : spanish }
    ) { request in
        checks.append(request)
        return request == spanish ? "No Spanish engine." : nil
    }
    #expect(blocked == ["one": "No Spanish engine.", "three": "No Spanish engine."])
    #expect(checks == [spanish, english])
}

@Test func minimumDurationSkipsShortClipsWithoutBlockingLongerRecordings() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, minimumDuration: { 3.0 }) { nil }
    let clips = [
        recording("zero", 1, 0.0),
        recording("tiny", 2, 1.4),
        recording("exact", 3, 3.0),
        recording("long", 4, 12.5),
    ]
    #expect(try await queue.pending(in: clips).map(\.id) == ["exact", "long"])
    #expect(try await queue.refresh(clips) == 2)
    try await queue.run(clips, deadline: Date().addingTimeInterval(30), exportWAV: wave)
    #expect(await speech.calls == ["exact", "long"])
}

@Test func minimumDurationAlsoAppliesWithPerRecordingLanguageChecks() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = LanguageGate(["spanish": "No Spanish engine."])
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: QueueSpeech(),
                                       minimumDuration: { 3.0 }, blockedRecordings: { await gate.reasons(for: $0) })
    let clips = [recording("tiny", 1, 1.4), recording("spanish", 2, 5), recording("english", 3, 5)]
    #expect(try await queue.pending(in: clips).map(\.id) == ["spanish", "english"])
    try await queue.run(clips, deadline: .now + 30) { await gate.exported($0) }
    #expect(await gate.exports == ["english"])
}
