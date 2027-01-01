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

@Test func downloadCountsFollowSavedRevisionsAndDoNotChangeQueueOrder() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(#"{"queuedCount":8}"#.utf8).write(to: root.appending(path: "auto-transcription.json"))
    let store = try TranscriptStore(directory: root)
    #expect(try await store.autoTranscriptionStatus().coverage == nil)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, minimumDuration: { 2 }) { nil }
    let group = TranscriptionGroup(id: UUID(), recordingIDs: ["ready", "small", "cloud", "bad", "unlisted"])
    let all = [recording("other", 1, 3), recording("ready", 2, 3), recording("bad", 3, 3),
               recording("small", 4, 1),
               TranscriptionRecording(id: "cloud", start: .now, duration: 8, revision: "a", inICloudDrive: true)]
    #expect(try await queue.refresh(all, group: group) == 3)
    let initial = try #require(try await store.autoTranscriptionStatus().coverage)
    #expect(initial.library.total == 5)
    #expect(initial.groupID == group.id)
    #expect(initial.group.total == 4)
    #expect(initial.group.queued == 2)
    #expect(initial.group.inCloud == 1)
    #expect(initial.group.tooShort == 1)
    #expect(initial.group.saved == 0)
    for _ in 1...3 {
        await speech.fail("bad")
        try await queue.run(all, deadline: .now + 30, group: group, exportWAV: wave)
    }
    #expect(await speech.calls == ["other", "ready", "bad", "bad", "bad"])
    let checked = try await store.autoTranscriptionStatus()
    let saved = try #require(checked.coverage)
    #expect(saved.library.total == 5)
    #expect(saved.library.saved == 2)
    #expect(saved.library.queued == checked.queuedCount)
    #expect(saved.group.saved == 1)
    #expect(saved.group.queued == 0)
    #expect(saved.group.retryLimit == 1)
    #expect(try await store.transcript(for: "ready") != nil)
    #expect(try await store.transcript(for: "bad") == nil)
    // Another all-replay download must get its own counts even if waiting is unchanged.
    let next = TranscriptionGroup(id: UUID(), recordingIDs: ["ready"])
    #expect(try await queue.refresh(all, group: next) == 0)
    let reopened = try TranscriptStore(directory: root)
    let replay = try #require(try await reopened.autoTranscriptionStatus().coverage)
    #expect(replay.groupID == next.id)
    #expect(replay.group.total == 1)
    #expect(replay.group.saved == 1)
    let changed = [recording("ready", 2, 4, "b"), recording("bad", 3, 4, "b")]
    #expect(try await queue.refresh(changed, group: group) == 2)
    let growth = try #require(try await store.autoTranscriptionStatus().coverage)
    #expect(growth.group.saved == 0)
    #expect(growth.group.queued == 2)
    #expect(growth.group.retryLimit == 0)
}

@Test func replayOfOlderAudioUpdatesCountsWithoutStartingSpeech() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let all = [recording("old", 1), recording("other", 2)]
    let group = TranscriptionGroup(id: UUID(), recordingIDs: ["old"])
    try await queue.run(all, deadline: .now + 30, recentSince: .now - 3600, group: group, exportWAV: wave)
    let status = try await store.autoTranscriptionStatus()
    #expect(status.coverage?.groupID == group.id)
    #expect(status.coverage?.library.queued == 2)
    #expect(status.coverage?.group.queued == 1)
    #expect(status.queuedCount == 2 && status.recentQueuedCount == 0)
    #expect(status.lastRun == nil && status.cursor == nil && status.attempts == nil)
    #expect(await speech.calls.isEmpty)
}

@Test func interruptedFinalChargingAttemptDoesNotCountAsTranscribed() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let all = [recording("clip", 10)]
    let group = TranscriptionGroup(id: UUID(), recordingIDs: ["clip"])
    for _ in 1...2 {
        await speech.fail("clip")
        try await queue.run(all, deadline: .now + 30, group: group, exportWAV: wave)
    }
    await #expect(throws: CancellationError.self) {
        try await queue.run(all, deadline: .now + 30, group: group,
                            exportWAV: { _ in throw CancellationError() })
    }
    let reopened = try TranscriptStore(directory: root)
    let status = try await reopened.autoTranscriptionStatus()
    let coverage = try #require(status.coverage)
    #expect(coverage.groupID == group.id)
    #expect(coverage.group == coverage.library)
    #expect(coverage.group.total == 1 && coverage.group.retryLimit == 1)
    #expect(coverage.group.saved == 0 && status.queuedCount == 0)
    #expect(try await reopened.transcript(for: "clip") == nil)
}

@Test func aThirdAttemptOnlyCountsASavedClipAfterCommit() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let group = TranscriptionGroup(id: UUID(), recordingIDs: ["clip"])
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let all = [recording("clip", 10)]
    for _ in 1...2 {
        await speech.fail("clip")
        try await queue.run(all, deadline: .now + 30, group: group, exportWAV: wave)
        #expect(try await store.autoTranscriptionStatus().coverage?.group.queued == 1)
    }
    try await queue.run(all, deadline: .now + 30, group: group, exportWAV: wave)
    let done = try #require(try await store.autoTranscriptionStatus().coverage)
    #expect(done.group.total == 1)
    #expect(done.group.saved == 1)
    #expect(done.group.retryLimit == 0)
    #expect(done.group.queued == 0)
    #expect(done.library == done.group)
    try await queue.run(all, deadline: .now + 30, recentSince: .distantPast, group: group, exportWAV: wave)
    #expect(try await store.autoTranscriptionStatus().coverage == done)
    #expect(await speech.calls.count == 3)
}

@Test func playbackInspectionOnlyReceivesSuccessfullyCommittedLocalSpeech() async throws {
    actor Observed {
        var ids: [String] = []
        func add(_ id: String) { ids.append(id) }
    }
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    await speech.fail("bad")
    let observed = Observed()
    let work = [recording("ok", 1), recording("bad", 2)]
    try await queue.run(work, deadline: .now + 30, afterCommit: { transcript, url in
        #expect(url.lastPathComponent == "synthetic.wav")
        let existing = try? await store.transcript(for: transcript.recordingID)
        #expect(existing?.segments.map(\.text) == transcript.segments.map(\.text))
        let status = try? await store.autoTranscriptionStatus()
        #expect(status?.lastTranscribedRecordingStart == transcript.recordingStart)
        await observed.add(transcript.recordingID)
    }, exportWAV: wave)
    #expect(await observed.ids == ["ok"])
    #expect(try await store.transcript(for: "bad") == nil)
}

@Test func syncYieldsBetweenClipsThenResumesWithFreshAudioFirst() async throws {
    actor Gate {
        var available = true
        var remaining: [Int] = []
        func interrupt() { available = false }
        func saved(_ count: Int) { remaining.append(count) }
    }
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let gate = Gate()
    let work = [recording("older", 1), recording("inflight", 2)]
    try await queue.run(work, deadline: .now + 30, recentSince: .distantPast,
                        mayStartClip: { await gate.available }, didSaveClip: { await gate.saved($0) }) { id in
        await gate.interrupt()
        return try await wave(id)
    }
    let paused = try await store.autoTranscriptionStatus()
    #expect(await speech.calls == ["inflight"])
    #expect(await gate.remaining == [1])
    #expect(paused.queuedCount == 1 && paused.recentInFlight == nil)
    #expect(paused.lastTranscribedRecordingStart == work.first { $0.id == "inflight" }?.source.start)
    #expect(paused.recentInterruptions?["older"] == nil && paused.attempts?["older"] == nil)
    #expect(await queue.hasReadySpeech)
    try await queue.run(work + [recording("new", 3)], deadline: .now + 30, recentSince: .distantPast,
                        didSaveClip: { await gate.saved($0) }, exportWAV: wave)
    #expect(await speech.calls == ["inflight", "new", "older"])
    #expect(await gate.remaining == [1, 1, 0])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

@Test func syncStartingDuringTranscriptReadDoesNotExportOrSpendARetry() async throws {
    actor Gate {
        var checks = 0
        func allowed() -> Bool { checks += 1; return checks == 1 }
    }
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let gate = Gate()
    let work = [recording("recent", 1)]
    try await queue.run(work, deadline: .now + 30, recentSince: .distantPast,
                        mayStartClip: { await gate.allowed() }) { _ in
        Issue.record("Started an export while syncing")
        throw CancellationError()
    }
    let paused = try await store.autoTranscriptionStatus()
    #expect(paused.queuedCount == 1 && paused.recentInFlight == nil)
    #expect(paused.recentInterruptions?["recent"] == nil && paused.attempts?["recent"] == nil)
    #expect(await speech.calls.isEmpty)
    try await queue.run(work, deadline: .now + 30, recentSince: .distantPast, exportWAV: wave)
    #expect(await speech.calls == ["recent"])
}

@Test func anInterruptedRecentClipYieldsToOtherSpeechAcrossRelaunch() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date().timeIntervalSince1970
    let cutoff = Date(timeIntervalSince1970: now - AutoTranscriptionQueue.recentWindow)
    let speech = QueueSpeech()
    let audio = [recording("previous", now - 900), recording("long", now - 600, 500)]
    let first = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
    await speech.delay("long")
    let pass = Task { try await first.run(audio, deadline: .now + 30, recentSince: cutoff, exportWAV: wave) }
    for await _ in speech.started.stream { break }
    pass.cancel()
    await #expect(throws: CancellationError.self) { try await pass.value }
    let store = try TranscriptStore(directory: root)
    let interrupted = try await store.autoTranscriptionStatus()
    #expect(interrupted.recentInFlight == "long")
    #expect(interrupted.lastTranscribedAt == nil)
    #expect(interrupted.lastTranscribedRecordingStart == nil)
    #expect(interrupted.recentQueuedCount == 2)
    let next = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    try await next.run(audio + [recording("new", now - 20)], deadline: .now + 30, recentSince: cutoff, exportWAV: wave)
    #expect(await speech.calls == ["long", "new", "previous", "long"])
    let done = try await store.autoTranscriptionStatus()
    #expect(done.recentInFlight == nil && done.cursor == nil && done.attempts?["long"] == nil)
    #expect(done.lastTranscribedAt != nil && done.queuedCount == 0 && done.recentQueuedCount == 0)
    #expect(done.lastTranscribedRecordingStart == audio[1].source.start)
    #expect(await next.completedClips == 3)
    #expect(await !next.hasReadySpeech)
}

@Test(arguments: [false, true])
func twiceInterruptedSpeechLeavesShortPassesForOtherClips(changedInput: Bool) async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date().timeIntervalSince1970
    let cutoff = Date(timeIntervalSince1970: now - AutoTranscriptionQueue.recentWindow)
    let long = recording("long", now - 900, 800)
    for _ in 0..<2 {
        let speech = QueueSpeech()
        await speech.delay("long")
        let q = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
        let pass = Task { try await q.run([long], deadline: .now + 30, recentSince: cutoff, exportWAV: wave) }
        for await _ in speech.started.stream { break }
        pass.cancel()
        await #expect(throws: CancellationError.self) { try await pass.value }
    }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let sameOrNew = changedInput ? recording("long", now - 900, 801, "b") : long
    _ = try await queue.refresh([sameOrNew])
    #expect(await queue.hasReadySpeech == changedInput)
    #expect(try await queue.needsCharging())
    let work = [sameOrNew, recording("older", now - 200_000), recording("new", now - 10)]
    try await queue.run(work, deadline: .now + 30, recentSince: cutoff, olderLimit: 1, exportWAV: wave)
    let status = try await store.autoTranscriptionStatus()
    #expect(status.cursor == nil && status.attempts?["long"] == nil)
    #expect(status.queuedCount == (changedInput ? 0 : 1))
    #expect(await !queue.hasReadySpeech)
    if changedInput {
        #expect(await speech.calls == ["new", "long", "older"])
    } else {
        try await queue.run(work, deadline: .now + 30, recentSince: cutoff, olderLimit: 1, exportWAV: wave)
        #expect(await speech.calls == ["new", "older"])
        #expect(try await queue.needsCharging())
        try await queue.run(work, deadline: .now + 30, exportWAV: wave)
        #expect(await speech.calls == ["new", "older", "long"])
        #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
    }
}

@Test func longerForegroundAttemptYieldsToNewSpeechAndDoesNotMoveTheChargingCursor() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let now = Date().timeIntervalSince1970
    let first = recording("first", now - 4000, 800)
    let second = recording("second", now - 2000, 800)
    let fresh = recording("fresh", now - 5)
    let work = [first, second, fresh]
    var initial = try await store.autoTranscriptionStatus()
    initial.recentInterruptions = [
        "first": .init(revision: first.source.recognitionInput, count: 2),
        "second": .init(revision: second.source.recognitionInput, count: 2)
    ]
    try await store.saveStatus(initial)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    func run(_ recovery: Bool) async throws {
        try await queue.run(work, deadline: .now + 30, recentSince: .now - 7200, olderLimit: 1,
                            recoverOneDeferred: recovery, exportWAV: wave)
    }
    try await run(true)
    #expect(await speech.calls.isEmpty)
    try await run(false)
    #expect(await speech.calls == ["fresh"])
    try await run(true)
    #expect(await speech.calls == ["fresh", "second"])
    #expect(await queue.hasReadySpeech)
    try await run(true)
    #expect(await speech.calls == ["fresh", "second", "first"])
    let final = try await store.autoTranscriptionStatus()
    #expect(final.queuedCount == 0)
    #expect(final.cursor == nil && final.attempts?.isEmpty != false)
    #expect(await !queue.hasReadySpeech)
}

@Test(arguments: [false, true])
func failedOrInterruptedLongRetrySurvivesRelaunchAndLeavesChargingAvailable(interrupt: Bool) async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let long = recording("long", Date().timeIntervalSince1970 - 900, 800)
    var initial = try await store.autoTranscriptionStatus()
    initial.recentInterruptions = ["long": .init(revision: long.source.recognitionInput, count: 2)]
    try await store.saveStatus(initial)
    let speech = QueueSpeech()
    if interrupt { await speech.delay("long") } else { await speech.fail("long") }
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let pass = Task {
        try await queue.run([long], deadline: .now + 30, recentSince: .now - 3600, olderLimit: 1,
                            recoverOneDeferred: true, exportWAV: wave)
    }
    if interrupt {
        for await _ in speech.started.stream { break }
        pass.cancel()
        await #expect(throws: CancellationError.self) { try await pass.value }
    } else { try await pass.value }
    let next = try TranscriptStore(directory: root)
    let status = try await next.autoTranscriptionStatus()
    #expect(status.shortPassCount(for: long) == 3)
    #expect(status.attempts?["long"] == nil && status.cursor == nil)
    let reopened = AutoTranscriptionQueue(store: next, transcriber: speech) { nil }
    for recovery in [false, true] {
        try await reopened.run([long], deadline: .now + 30, recentSince: .now - 3600, olderLimit: 1,
                               recoverOneDeferred: recovery, exportWAV: wave)
    }
    #expect(await speech.calls == ["long"])
    #expect(try await reopened.needsCharging())
    try await reopened.run([long], deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls == ["long", "long"])
    #expect(try await next.autoTranscriptionStatus().queuedCount == 0)
}

@Test func chargingPrioritizesTheLastHourBeforeNotesWithoutSkippingTheBacklog() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let speech = QueueSpeech()
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let cutoff = Date(timeIntervalSince1970: 10_000)
    let old = [recording("one", 2), recording("two", 3)]
    let recent = (1...13).map { recording("new-\($0)", 10_000 + Double($0)) }
    let priority = (2...13).reversed().map { "new-\($0)" }
    try await queue.run(recent + old, deadline: .now + 30, chargingPrioritySince: cutoff,
                        beforeChargingBacklog: {
        #expect(await speech.calls == priority)
        let status = try await store.autoTranscriptionStatus()
        #expect(status.cursor == nil && status.queuedCount == 3)
    }, exportWAV: wave)
    #expect(await speech.calls == priority + ["one", "two", "new-1"])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

@Test func interruptedChargingPriorityReturnsToOrdinaryRotationOnRelaunch() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let speech = QueueSpeech()
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let cutoff = Date(timeIntervalSince1970: 10_000)
    let work = [recording("old", 10), recording("new", 10_001)]
    await speech.delay("new")
    let pass = Task {
        try await queue.run(work, deadline: .now + 30, chargingPrioritySince: cutoff, exportWAV: wave)
    }
    for await _ in speech.started.stream { break }
    pass.cancel()
    _ = try? await pass.value
    let after = try await store.autoTranscriptionStatus()
    #expect(after.cursor == nil && after.attempts?["new"]?.count == 1)
    #expect(after.repairBeforePriority == true)
    let reopened = try TranscriptStore(directory: root)
    let next = AutoTranscriptionQueue(store: reopened, transcriber: speech) { nil }
    try await next.run(work + [recording("incoming", 10_002)], deadline: .now + 30,
                       chargingPrioritySince: cutoff, beforeChargingBacklog: {
        #expect(await speech.calls == ["new"])
    }, exportWAV: wave)
    #expect(await speech.calls == ["new", "incoming", "old", "new"])
    #expect(try await reopened.autoTranscriptionStatus().repairBeforePriority == nil)
}

@Test func aLargeArchiveSeparatesNewAudioAndKeepsAnOlderBacklogReady() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let speech = QueueSpeech()
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let now = Date().timeIntervalSince1970
    let cutoff = Date(timeIntervalSince1970: now - AutoTranscriptionQueue.recentWindow)
    let old = (0..<6464).map { recording("old-\($0)", Double($0)) }
    let audio = old + [recording("recent", now - 80), recording("latest", now - 40)]
    #expect(try await queue.refresh(audio) == 6466)
    #expect(try await store.autoTranscriptionStatus().recentQueuedCount == 2)
    try await queue.run(audio, deadline: .now + 30, recentSince: cutoff, olderLimit: 24, exportWAV: wave)
    #expect(await speech.calls.prefix(3) == ["latest", "recent", "old-6463"])
    let status = try await store.autoTranscriptionStatus()
    #expect(status.recentQueuedCount == 0 && status.queuedCount == 6440)
    #expect(await queue.completedClips == 26)
    #expect(await queue.hasReadySpeech)

    // Another recording arrives between passes. It gets the first turn and
    // the older work continues without repeating the 24 already saved.
    let next = audio + [recording("incoming", now)]
    try await queue.run(next, deadline: .now + 30, recentSince: cutoff, olderLimit: 24, exportWAV: wave)
    let calls = await speech.calls
    #expect(calls.count == 51)
    #expect(Array(calls.dropFirst(26).prefix(2)) == ["incoming", "old-6439"])
    #expect(Set(calls).count == calls.count)
    let after = try await store.autoTranscriptionStatus()
    #expect(after.recentQueuedCount == 0 && after.queuedCount == 6416)
    #expect(after.lastTranscribedAt != nil)
    #expect(after.cursor == nil)
}

@Test func unavailableSpeechDoesNotUseTheOlderClipAllowance() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, blockedRecordings: { ids in
        Dictionary(uniqueKeysWithValues: ids.filter { $0.hasPrefix("blocked") }.map { ($0, "Needs a model") })
    })
    let audio = (1...24).map { recording("blocked\($0)", Double($0)) } + [recording("available", 0)]
    for _ in 0..<2 {
        try await queue.run(audio, deadline: .now + 30, recentSince: Date(timeIntervalSince1970: 1000),
                            olderLimit: 24, exportWAV: wave)
    }
    #expect(await speech.calls == ["available"])
    let status = try await store.autoTranscriptionStatus()
    #expect(status.queuedCount == 24)
    #expect(status.engineUnavailableReason == "Needs a model")
    #expect(status.cursor == nil)
}

@Test func recentSpeechIncludesShortRepliesAndGraduallyCatchesUpOnOlderMeetings() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let audio = [recording("earliest", 1), recording("middle", 20), recording("yes", 110, 0.8),
                 recording("meeting", 102, 6), recording("no", 113, 1.5)]
    let cutoff = Date(timeIntervalSince1970: 100)
    try await queue.run(audio, deadline: .now + 30, recentSince: cutoff, olderLimit: 1, exportWAV: wave)
    #expect(await speech.calls == ["no", "yes", "meeting", "middle"])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
    try await queue.run(audio, deadline: .now + 30, recentSince: cutoff, olderLimit: 1, exportWAV: wave)
    #expect(await speech.calls == ["no", "yes", "meeting", "middle", "earliest"])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

@Test func foregroundUsesNewestEligibleAudioFirstWithoutMovingTheChargingQueue() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, minimumDuration: { 3.0 }) { nil }
    let audio = [recording("old", 1, 10), recording("middle", 95, 10), recording("latest", 200, 12),
                 recording("tiny", 208, 1),
                 TranscriptionRecording(id: "cloud", start: .now, duration: 15, revision: "1", inICloudDrive: true)]
    for _ in 0..<2 {
        try await queue.run(audio, deadline: .now + 30, recentSince: Date(timeIntervalSince1970: 100), exportWAV: wave)
    }
    #expect(await speech.calls == ["latest", "middle"])
    let status = try await store.autoTranscriptionStatus()
    #expect(status.cursor == nil)
    #expect(status.queuedCount == 1)
    try await queue.run(audio, deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls == ["latest", "middle", "old"])
}

@Test func interruptedForegroundPassDoesNotSpendAChargingAttempt() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let speech = QueueSpeech()
    await speech.delay("latest")
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech) { nil }
    let work = Task {
        try await queue.run([recording("latest", 200, 12)], deadline: .now + 30,
                            recentSince: .distantPast, exportWAV: wave)
    }
    for await _ in speech.started.stream { break }
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.attempts?["latest"] == nil)
    #expect(status.queuedCount == 1)
}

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

/// Availability whose next check can be held mid-call. The result is taken when the check starts,
/// so a held check returns what it saw then, like a slow engine query racing a language change.
private actor HeldAvailability {
    private var blocked: [String: String]
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldSignal: CheckedContinuation<Void, Never>?
    init(_ blocked: [String: String]) { self.blocked = blocked }
    func holdNextCheck() { holdNext = true }
    func unblock() { blocked = [:] }
    func reasons(for ids: [String]) async -> [String: String] {
        let result = blocked.filter { ids.contains($0.key) }
        if holdNext {
            holdNext = false
            heldSignal?.resume()
            heldSignal = nil
            await withCheckedContinuation { held = $0 }
        }
        return result
    }
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { heldSignal = $0 }
    }
    func release() {
        held?.resume()
        held = nil
    }
}

/// Review round 3, bug 1: a deadline that interrupts servable work must leave the queue asking for a wake.
@Test func interruptedRunKeepsAServableBacklogAskingForChargingWakes() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = LanguageGate(["spanish": "No Spanish engine."])
    let speech = QueueSpeech()
    await speech.delay("english")
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech,
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let spanish = recording("spanish", 1)
    #expect(try await queue.refresh([spanish]) == 1)
    #expect(try await !queue.needsCharging())
    // English arrives while locked (no refresh), and a charging wake is cut off mid-transcription.
    await #expect(throws: TranscriptionWorkError.deadlineReached) {
        try await queue.run([spanish, recording("english", 2)], deadline: .now + 1) { await gate.exported($0) }
    }
    #expect(await speech.calls == ["english"])
    #expect(await queue.servableCount == 1)
    #expect(try await queue.needsCharging())
}

/// Review round 3, bug 2A: a refresh suspended in its engine check while a run finishes must not
/// overwrite the run's newer servable count when it resumes.
@Test func aRefreshThatResumesAfterARunKeepsTheRunsServableCount() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = HeldAvailability(["spanish": "No Spanish engine."])
    await gate.holdNextCheck()
    let store = try TranscriptStore(directory: root)
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech(),
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let work = [recording("spanish", 1), recording("english", 2)]
    let refreshing = Task { try await queue.refresh(work) }
    await gate.waitUntilHeld()
    try await queue.run(work, deadline: .now + 30, exportWAV: wave)
    #expect(await queue.servableCount == 0)
    await gate.release()
    _ = try? await refreshing.value
    #expect(await queue.servableCount == 0)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
}

/// Review round 3, bug 2B: a cancelled older refresh that resumes after a newer one must not
/// overwrite the newer servable count.
@Test func aCancelledOlderRefreshNeverOverwritesANewerOne() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = HeldAvailability(["spanish": "No Spanish engine."])
    await gate.holdNextCheck()
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: QueueSpeech(),
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let spanish = [recording("spanish", 1)]
    let older = Task { try await queue.refresh(spanish) }
    await gate.waitUntilHeld()
    // The owner installs Spanish; a newer refresh sees it as servable.
    await gate.unblock()
    #expect(try await queue.refresh(spanish) == 1)
    #expect(await queue.servableCount == 1)
    older.cancel()
    await gate.release()
    _ = try? await older.value
    #expect(await queue.servableCount == 1)
    #expect(try await queue.needsCharging())
}

/// Review round 3, bug 2: a check cancelled while it waits on an engine query stops instead of returning.
@Test func blockedRecordingsStopsWhenCancelledDuringACheck() async throws {
    let check = Task {
        try await OnDeviceTranscriber.blockedRecordings(
            ["one"], language: { _ in TranscriptionLocale(locale: Locale(identifier: "es_US"), allowsEnglishFallback: false) }
        ) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return "No Spanish engine."
        }
    }
    await #expect(throws: CancellationError.self) { try await check.value }
}

/// Fails every store write of one kind after the first `allowed` ones with ENOSPC, like a disk that fills mid-run.
private final class FullAfterWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private let step: String
    init(allowed: Int, step: String = "status.write") { remaining = allowed; self.step = step }
    func check(_ step: String) throws {
        guard step == self.step else { return }
        let full = lock.withLock {
            remaining -= 1
            return remaining < 0
        }
        if full { throw POSIXError(.ENOSPC) }
    }
}

/// Merge with #43: the servable count is tracked before each status write, so a write that hits a full
/// disk leaves it accurate. Wakes stop while the store waits for space, and once space returns they follow
/// the work an engine can actually serve.
@Test func aFullDiskStatusWriteStillLeavesAnAccurateServableCount() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let space = await stubbedSpace(store, 64 << 20)
    let gate = LanguageGate(["spanish": "No Spanish engine."])
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech(),
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let spanish = recording("spanish", 1)
    #expect(try await queue.refresh([spanish]) == 1)
    #expect(await queue.servableCount == 0)

    // English arrives while locked. The run's first status write fits; the next, for the skipped
    // Spanish recording, hits a full disk before English is exported.
    let disk = FullAfterWrites(allowed: 1)
    await store.setCheckpoint { try disk.check($0) }
    await #expect(throws: POSIXError.self) {
        try await queue.run([spanish, recording("english", 2)], deadline: .now + 30, exportWAV: wave)
    }
    #expect(await queue.servableCount == 1)
    #expect(await store.isWaitingForSpace())
    #expect(try await !queue.needsCharging())
    // A different download with identical counts is display-only. The
    // checkpoint still throws on every write, so this must not hit the disk.
    let replay = TranscriptionGroup(id: UUID(), recordingIDs: ["english"])
    #expect(try await queue.refresh([spanish, recording("english", 2)], group: replay) == 2)
    #expect(try await store.autoTranscriptionStatus().coverage?.groupID == nil)
    #expect(await store.isWaitingForSpace())
    space.value += TranscriptStore.retryGrowth
    #expect(await !store.isWaitingForSpace())
    #expect(try await store.autoTranscriptionStatus().queuedCount == 2)
    #expect(try await queue.needsCharging())

    // A refresh whose queued-count write hits a full disk still publishes the servable count it found:
    // English was deleted, so only blocked Spanish is left and no wake is needed once space returns.
    await #expect(throws: POSIXError.self) { try await queue.refresh([spanish]) }
    #expect(await queue.servableCount == 0)
    await store.setCheckpoint { _ in }
    space.value += TranscriptStore.retryGrowth
    #expect(await !store.isWaitingForSpace())
    #expect(try await !queue.needsCharging())
}

/// A transcriber whose first call is held until released, like a long English recording still
/// transcribing while the owner changes something in Settings. Later calls return at once.
private actor HeldSpeech: Transcriber {
    private var holdNext = true
    private var held: CheckedContinuation<Void, Never>?
    private var startedSignal: CheckedContinuation<Void, Never>?
    private(set) var calls: [String] = []
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        calls.append(recordingID)
        if holdNext {
            holdNext = false
            startedSignal?.resume()
            startedSignal = nil
            await withCheckedContinuation { held = $0 }
        }
        return .transcribed(Transcript(recordingID: recordingID, recordingStart: recordingStart,
                                       segments: [.init(startOffset: 0, endOffset: 1, text: "Synthetic held words.")],
                                       engine: .speechRecognizer, localeIdentifier: "en_US"))
    }
    func waitUntilStarted() async {
        if held != nil { return }
        await withCheckedContinuation { startedSignal = $0 }
    }
    func release() {
        held?.resume()
        held = nil
    }
}

/// Codex review on ea5f0d7: a language that becomes available while a run is transcribing (Spanish
/// installed in Settings while English transcribes) must leave its recordings asking for a charging
/// wake when the run ends, not stalled until some later refresh.
@Test func aLanguageInstalledDuringARunStillAsksForAChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let gate = LanguageGate(["spanish": "No Spanish engine."])
    let speech = HeldSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech,
                                       blockedRecordings: { await gate.reasons(for: $0) })
    let work = [recording("spanish", 1), recording("english", 2)]
    let running = Task { try await queue.run(work, deadline: .now + 30, exportWAV: wave) }
    await speech.waitUntilStarted()
    // The owner installs Spanish mid-run, and the host refreshes.
    await gate.unblock()
    #expect(try await queue.refresh(work) == 2)
    await speech.release()
    try await running.value
    #expect(await speech.calls == ["english"])
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
    // Summarize the English day so only the transcription queue can ask for a wake.
    for day in try await store.daysNeedingSummary() {
        try #require(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic summary."),
                                                 for: store.transcriptDay(day)))
    }
    #expect(try await store.daysNeedingSummary().isEmpty)
    #expect(try await queue.needsCharging())
    // The wake's run serves Spanish.
    try await queue.run(work, deadline: .now + 30, exportWAV: wave)
    #expect(await speech.calls == ["english", "spanish"])
    #expect(try await queue.pending(in: work).isEmpty)
}

/// Engine issues per recording, like the per-language checks Keeper makes before any export.
private actor EngineIssues {
    var issues: [String: RecordingEngineIssue]
    var exports: [String] = []
    init(_ issues: [String: RecordingEngineIssue]) { self.issues = issues }
    func issues(for ids: [String]) -> [String: RecordingEngineIssue] { issues.filter { ids.contains($0.key) } }
    func clear() { issues = [:] }
    func exported(_ id: String) -> URL {
        exports.append(id)
        return URL(fileURLWithPath: "/synthetic.wav")
    }
}

private let busySpanish = RecordingEngineIssue(
    reason: "On-device Spanish speech recognition (es_US) is temporarily unavailable. Try again later.", retryLater: true)
private let missingSpanish = RecordingEngineIssue(
    reason: "No on-device Spanish speech engine is installed (es_US).", retryLater: false)

/// Codex review on 266f65b: an installed recognizer that briefly reports itself unavailable is not a
/// missing model. Its recordings keep asking for charging wakes so an unattended queue retries, and a
/// run that can only meet that recognizer ends without exporting or using an attempt.
@Test func aTemporarilyUnavailableRecognizerStillAsksForAChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let engines = EngineIssues(["spanish": busySpanish])
    let speech = QueueSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, engineIssues: { await engines.issues(for: $0) })
    let spanish = [recording("spanish", 1)]
    #expect(try await queue.refresh(spanish) == 1)
    #expect(try await queue.needsCharging())

    try await queue.run(spanish, deadline: .now + 30) { await engines.exported($0) }
    let status = try await store.autoTranscriptionStatus()
    #expect(status.attempts == nil)
    #expect(status.queuedCount == 1)
    #expect(status.engineUnavailableReason == busySpanish.reason)
    #expect(await engines.exports.isEmpty)
    #expect(await speech.calls.isEmpty)
    #expect(try await queue.needsCharging())

    // Once the recognizer is ready again, the next run transcribes it.
    await engines.clear()
    try await queue.run(spanish, deadline: .now + 30) { await engines.exported($0) }
    #expect(await engines.exports == ["spanish"])
    #expect(try await queue.pending(in: spanish).isEmpty)
}

/// The control for the case above: a missing model needs the owner, so it still asks for no wake.
@Test func aMissingModelStillAsksForNoChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let engines = EngineIssues(["spanish": missingSpanish])
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: QueueSpeech(),
                                       engineIssues: { await engines.issues(for: $0) })
    let spanish = [recording("spanish", 1)]
    #expect(try await queue.refresh(spanish) == 1)
    #expect(try await !queue.needsCharging())
    try await queue.run(spanish, deadline: .now + 30) { await engines.exported($0) }
    #expect(try await !queue.needsCharging())
    #expect(await engines.exports.isEmpty)
}

/// No #36 wake loop: while the only servable work waits on a busy recognizer, the next charging run
/// starts no sooner than `temporaryRetryDelay`. Work an engine can serve now, or a daily note, asks for
/// a run as soon as the system allows; work that needs the owner asks for none.
@Test func aBacklogWaitingOnlyOnABusyRecognizerSpacesItsChargingWakes() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let engines = EngineIssues(["spanish": busySpanish, "missing": missingSpanish])
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech(), engineIssues: { await engines.issues(for: $0) })
    let spanish = recording("spanish", 1)
    let missing = recording("missing", 2)
    #expect(try await queue.nextChargingRun() == nil)
    #expect(try await queue.refresh([missing]) == 1)
    #expect(try await queue.nextChargingRun() == nil)

    let before = Date()
    try await queue.run([spanish, missing], deadline: .now + 30) { await engines.exported($0) }
    let retry = try #require(try await queue.nextChargingRun())
    #expect(retry >= before.addingTimeInterval(AutoTranscriptionQueue.temporaryRetryDelay))
    #expect(retry <= Date().addingTimeInterval(AutoTranscriptionQueue.temporaryRetryDelay))
    #expect(try await store.autoTranscriptionStatus().attempts == nil)
    #expect(await engines.exports.isEmpty)
    // A run in that window still ends at once without an attempt, and keeps the spacing.
    try await queue.run([spanish, missing], deadline: .now + 30) { await engines.exported($0) }
    #expect(try await queue.nextChargingRun()! > Date().addingTimeInterval(AutoTranscriptionQueue.temporaryRetryDelay - 60))
    #expect(try await store.autoTranscriptionStatus().attempts == nil)

    // A recording an engine can serve now asks for a run without waiting.
    #expect(try await queue.refresh([spanish, missing, recording("english", 3)]) == 3)
    #expect(try await queue.nextChargingRun() == .distantPast)
    try await queue.run([spanish, missing, recording("english", 3)], deadline: .now + 30) { await engines.exported($0) }
    #expect(await engines.exports == ["english"])
    // English left a day needing its note, which needs no recognizer.
    #expect(try await !store.daysNeedingSummary().isEmpty)
    #expect(try await queue.nextChargingRun() == .distantPast)
}

/// Engine checks that answer from a script, one entry per call; a nil entry throws, like a check cut
/// off by the charging deadline.
private actor ScriptedEngines {
    struct CheckFailed: Error {}
    private var script: [[String: RecordingEngineIssue]?]
    init(_ script: [[String: RecordingEngineIssue]?]) { self.script = script }
    func issues(for ids: [String]) throws -> [String: RecordingEngineIssue] {
        guard !script.isEmpty, let next = script.removeFirst() else { throw CheckFailed() }
        return next.filter { ids.contains($0.key) }
    }
}

/// Round 4, item 1: when the refresh a run replays at its end fails before publishing, the count the run
/// published from its older engine check must not stop wakes for a language installed mid-run.
@Test func aFailedEndOfRunRefreshStillAsksForAChargingWake() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    // The run's own check: Spanish missing. The refresh mid-run: installed. The end-of-run refresh: fails.
    let engines = ScriptedEngines([["spanish": missingSpanish], [:], nil])
    let speech = HeldSpeech()
    let queue = AutoTranscriptionQueue(store: store, transcriber: speech, engineIssues: { try await engines.issues(for: $0) })
    let work = [recording("spanish", 1), recording("english", 2)]
    let running = Task { try await queue.run(work, deadline: .now + 30, exportWAV: wave) }
    await speech.waitUntilStarted()
    #expect(try await queue.refresh(work) == 2)
    await speech.release()
    await #expect(throws: ScriptedEngines.CheckFailed.self) { try await running.value }
    #expect(try await store.autoTranscriptionStatus().queuedCount == 1)
    for day in try await store.daysNeedingSummary() {
        try #require(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic summary."),
                                                 for: store.transcriptDay(day)))
    }
    #expect(try await queue.needsCharging())
}

@Test func aFailedClipIsCountedApartFromASavedOne() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let speech = QueueSpeech()
    await speech.fail("broken")
    let queue = AutoTranscriptionQueue(store: try TranscriptStore(directory: root), transcriber: speech) { nil }
    try await queue.run([recording("older", 1), recording("broken", 2)], deadline: .now + 30,
                        recentSince: .distantPast, exportWAV: wave)
    #expect(await queue.completedClips == 1)
    #expect(await queue.failedClips == 1)
}

/// The first clip is saved, then the disk fills. The status write still fits and must not hide the wait.
@Test func aFullDiskAfterASavedClipLeavesTheQueueWaitingForSpace() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptStore(directory: root)
    let space = await stubbedSpace(store, 64 << 20)
    let queue = AutoTranscriptionQueue(store: store, transcriber: QueueSpeech()) { nil }
    let disk = FullAfterWrites(allowed: 1, step: "save.record.write")
    await store.setCheckpoint { try disk.check($0) }
    try await queue.run([recording("first", 1), recording("second", 2)], deadline: .now + 30,
                        recentSince: .distantPast, exportWAV: wave)
    #expect(await queue.completedClips == 1)
    #expect(await queue.failedClips == 1)
    #expect(await queue.isWaitingForSpace())
    space.value += TranscriptStore.retryGrowth
    #expect(await !queue.isWaitingForSpace())
}
