import Foundation
@testable import PendantTranscripts
import Testing

// Round 17 review of PR #28 at 4c95201 (Codex). A save, a summary save and a rebuild are recoverable
// when the disk fills while they run: whatever write fails, and wherever the app stops, a recording
// whose only copy is in the search database survives, the saved words are the old ones or the new
// ones, and everything reads and searches once space returns. `main` (tcmain, `RecoverableWriteMainTests`)
// loses that recording in the same cases. Synthetic data only.

private let bluebird = "dev:1:e1:10:0", kestrel = "dev:1:e1:20:0", osprey = "dev:1:e1:50:0"
private let oneDay = 86_400.0

private func noon() throws -> Date { try #require(ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")) }

private func spoken(_ id: String, _ word: String, at start: Date, count: Int = 12) -> Transcript {
    Transcript(recordingID: id, recordingStart: start,
               segments: (0..<count).map {
                   TranscriptSegment(startOffset: Double($0) * 0.75, endOffset: Double($0) * 0.75 + 0.5,
                                     text: "\(word) \($0)", confidence: 0.9)
               },
               engine: .speechAnalyzer, localeIdentifier: "en_US")
}

private func record(containing text: String, in directory: URL) throws -> URL {
    let records = directory.appending(path: "recordings", directoryHint: .isDirectory)
    for file in try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
    where (try? String(contentsOf: file, encoding: .utf8))?.contains(text) == true {
        return file
    }
    throw CocoaError(.fileNoSuchFile)
}

/// Codex's library: Bluebird and Kestrel on Dec 1 with a summary, and Osprey on Dec 3 whose record is
/// gone, so its only copy is in the search database.
private func library(in directory: URL, reserve: Int64 = 0) async throws -> TranscriptStore {
    let start = try noon()
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    await store.useFreeSpace(reserve: reserve)
    try await store.save(spoken(bluebird, "Bluebird", at: start))
    try await store.save(spoken(kestrel, "Kestrel", at: start.addingTimeInterval(600)))
    try await store.save(spoken(osprey, "Osprey", at: start.addingTimeInterval(2 * oneDay)))
    try FileManager.default.removeItem(at: record(containing: "Osprey", in: directory))
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: "Old synthetic note."),
                                        for: store.transcriptDay("2026-12-01")))
    return store
}

/// The three writes under test.
enum RecoverableOperation: String, CaseIterable, Sendable {
    /// Bluebird's words replaced, Bluebird to Wren.
    case save
    /// Dec 1's summary replaced.
    case summary
    /// A rebuild a read needs, the projection stamp gone.
    case rebuild

    func run(on store: TranscriptStore, in directory: URL) async throws {
        switch self {
        case .save: try await store.save(spoken(bluebird, "Wren", at: noon()))
        case .summary:
            let day = try await store.transcriptDay("2026-12-01")
            _ = try await store.saveSummary(DailySummary(engine: .extractive, text: "New synthetic note."), for: day)
        case .rebuild:
            try? FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
            try await store.rebuild()
        }
    }
}

/// Codex's invariants, on `store` if given and on a store reopened on `directory`: Osprey, only in the
/// search database, is found; Bluebird's words are the old or the new ones, and search and the day read
/// agree with the record; Kestrel is found; Dec 1's summary is the old or the new one. Then a rebuild
/// from scratch keeps Osprey and writes Dec 1's export with the words saved. Returns Bluebird's word.
@discardableResult
private func expectRecovered(_ directory: URL, store: TranscriptStore? = nil, _ label: String) async throws -> String {
    var word = ""
    // A small file system holds less than the margin, so reopened stores keep none, as `library` does.
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    await reopened.useFreeSpace(reserve: 0)
    for each in [store, reopened].compactMap({ $0 }) {
        #expect(Set(try await each.search("Osprey").map(\.recordingID)) == [osprey], "\(label)")
        #expect(Set(try await each.search("Kestrel").map(\.recordingID)) == [kestrel], "\(label)")
        let text = try await each.transcript(for: bluebird)?.segments.first?.text ?? ""
        #expect(text == "Bluebird 0" || text == "Wren 0", "\(label): \(text)")
        word = String(text.prefix { $0 != " " })
        let other = word == "Wren" ? "Bluebird" : "Wren"
        #expect(Set(try await each.search(word).map(\.recordingID)) == [bluebird], "\(label)")
        #expect(try await each.search(other).isEmpty, "\(label)")
        let day = try await each.transcriptDay("2026-12-01")
        #expect(day.passages.first?.text.hasPrefix(word) == true, "\(label)")
        if word == "Bluebird" {
            #expect(["Old synthetic note.", "New synthetic note."].contains(day.summary?.text ?? ""), "\(label)")
        }
        // A read finishes an interrupted write's exports: Dec 1's export holds the words saved.
        let current = (try? String(contentsOf: directory.appending(path: "transcripts/2026-12-01.md"), encoding: .utf8)) ?? ""
        #expect(current.contains("\(word) 0") && !current.contains("\(other) 0"), "\(label): export")
    }
    let fresh = try TranscriptStore(directory: directory, timeZone: .gmt)
    await fresh.useFreeSpace(reserve: 0)
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-projections").path), "\(label)")
    try? FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    #expect(Set(try await fresh.search("Osprey").map(\.recordingID)) == [osprey], "\(label): after a rebuild")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "transcripts").path)) ?? []
    #expect(names.contains("2026-12-01.md") && names.contains("2026-12-03.md"), "\(label): \(names.sorted())")
    let export = (try? String(contentsOf: directory.appending(path: "transcripts/2026-12-01.md"), encoding: .utf8)) ?? ""
    #expect(export.contains("\(word) 0"), "\(label)")
    #expect(!export.contains(word == "Wren" ? "Bluebird 0" : "Wren 0"), "\(label)")
    #expect((try? String(contentsOf: directory.appending(path: "transcripts/2026-12-03.md"), encoding: .utf8))?.contains("Osprey 0") == true,
            "\(label)")
    return word
}

/// The steps a hook saw, and what it does at each.
private final class StepHook: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [TranscriptWriteStep] = []
    private let action: @Sendable (TranscriptWriteStep, Int) throws -> Void
    init(_ action: @escaping @Sendable (TranscriptWriteStep, Int) throws -> Void) { self.action = action }
    var seen: [TranscriptWriteStep] { lock.withLock { steps } }
    func callAsFunction(_ step: TranscriptWriteStep) throws {
        let index = lock.withLock { steps.append(step); return steps.count - 1 }
        try action(step, index)
    }
}

/// Codex, round 17: ENOSPC injected at every write step of a save, a summary save and a rebuild, once,
/// then space returns. The operation throws or completes; either way nothing is lost.
@Test func noWriteStepThatFailsForSpaceCostsARecording() async throws {
    var matrix: [String] = []
    for operation in RecoverableOperation.allCases {
        for target in TranscriptWriteStep.allCases {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try await library(in: directory)
            let failing = StepHook { _, _ in }
            let fired = FiredOnce()
            await store.useWriteHook { step in
                try failing(step)
                if step == target, fired.fire() { throw CocoaError(.fileWriteOutOfSpace) }
            }
            let outcome: String
            do {
                try await operation.run(on: store, in: directory)
                outcome = "completed"
            } catch {
                outcome = "threw"
            }
            await store.useWriteHook(nil)
            let label = "\(operation) at \(target)"
            if !failing.seen.contains(target) {
                #expect(outcome == "completed", "\(label)")
                continue
            }
            let word = try await expectRecovered(directory, store: store, label)
            matrix.append("\(operation.rawValue) \(target.rawValue): \(outcome), Bluebird \(word), Osprey kept")
        }
    }
    print("ENOSPC matrix:\n" + matrix.joined(separator: "\n"))
    #expect(matrix.count >= 9)
}

private final class FiredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}

/// Codex, round 17: a crash-point sweep. The library is copied as it stands just before every write of
/// a save, a summary save and a rebuild, and after the last, as if the app stopped there; a relaunch on
/// each copy keeps every invariant.
@Test func aRelaunchAfterAnyWriteStepLosesNothing() async throws {
    let crashes = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: crashes) }
    var count = 0
    for operation in RecoverableOperation.allCases {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await library(in: directory)
        let hook = StepHook { step, index in
            try FileManager.default.copyItem(at: directory, to: crashes.appending(path: "\(operation)-\(index)-\(step)"))
        }
        await store.useWriteHook { try hook($0) }
        try await operation.run(on: store, in: directory)
        await store.useWriteHook(nil)
        try FileManager.default.copyItem(at: directory, to: crashes.appending(path: "\(operation)-done"))
        #expect(!hook.seen.isEmpty, "\(operation)")
        print("crash points, \(operation): \(hook.seen.map(\.rawValue).joined(separator: ", ")), done")
    }
    for name in try FileManager.default.contentsOfDirectory(atPath: crashes.path).sorted() {
        try await expectRecovered(crashes.appending(path: name), name)
        count += 1
    }
    #expect(count >= 12)
}

/// Codex's exact interleaving, round 17, on a small file system: the free-space guard passes, then
/// while the save holds the search database another write (a Private mark, or an AI note) and other
/// apps leave 0 to 48 KiB, at every write step of a save, a summary save and a rebuild. Once space
/// returns, nothing is lost. Runs only where `PENDANT_SMALL_DISK` names a small file system.
func theDiskFillingDuringAWriteNeverCostsARecording() async throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PENDANT_SMALL_DISK"]))
    enum Other: String, CaseIterable { case privateMark, aiNote }
    var outcomes: [String: Int] = [:]
    for operation in RecoverableOperation.allCases {
        for target in TranscriptWriteStep.allCases {
            for other in Other.allCases {
                for budget in [0, 8_192, 24_576, 32_768, 36_864, 49_152] {
                    let directory = root.appending(path: "library")
                    let assistant = root.appending(path: "assistant")
                    let filler = root.appending(path: "filler")
                    defer {
                        try? FileManager.default.removeItem(at: filler)
                        try? FileManager.default.removeItem(at: assistant)
                        try? FileManager.default.removeItem(at: directory)
                    }
                    let store = try await library(in: directory)
                    let fired = FiredOnce()
                    await store.useWriteHook { step in
                        guard step == target, fired.fire() else { return }
                        try FileManager.default.createDirectory(at: assistant, withIntermediateDirectories: true)
                        switch other {
                        case .privateMark:
                            try Data(#"{"schema":4,"days":[],"recordings":[{"device":"dev","session":1,"epoch":"e1"}]}"#.utf8)
                                .write(to: assistant.appending(path: "private-marks.json"))
                        case .aiNote:
                            try Data(repeating: 0x61, count: 2_048).write(to: assistant.appending(path: "ai-notes.json"))
                        }
                        try fill(root, leaving: budget, with: filler)
                    }
                    let outcome: String
                    do {
                        try await operation.run(on: store, in: directory)
                        outcome = "completed"
                    } catch {
                        outcome = "threw"
                    }
                    await store.useWriteHook(nil)
                    try? FileManager.default.removeItem(at: filler)
                    guard fired.fire() == false else { continue }
                    let word = try await expectRecovered(directory, store: store, "\(operation) at \(target), \(other), \(budget)")
                    outcomes["\(operation.rawValue) \(target.rawValue): \(outcome), Bluebird \(word)", default: 0] += 1
                }
            }
        }
    }
    print("disk filled during a write:\n" + outcomes.keys.sorted().map { "\($0) x\(outcomes[$0]!)" }.joined(separator: "\n"))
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

// MARK: The queue and the summary under the free-space guard (Codex mediums 1 to 3)

/// Free space a test sets.
private final class Space: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(_ value: Int64) { self.value = value }
    var bytes: Int64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Speech that returns about `size` bytes of words.
private struct LongSpeech: Transcriber {
    let size: Int
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        let line = String(repeating: "synthetic ", count: 9) + "words"
        return .transcribed(Transcript(recordingID: recordingID, recordingStart: recordingStart,
                                       segments: (0..<max(1, size / 120)).map {
                                           TranscriptSegment(startOffset: Double($0), endOffset: Double($0) + 0.5, text: line)
                                       },
                                       engine: .speechAnalyzer, localeIdentifier: "en_US"))
    }
}

private actor Calls {
    var count = 0
    func add() { count += 1 }
}

/// Keeper's charging run (`KeeperChargingRun.perform` with `runCharging`'s `deferred`): after a run,
/// a wake is asked for while `needsCharging()`; after a failed run, unless the failure is a refusal for
/// space or `needsCharging()` is false.
private func chargingRun(_ queue: AutoTranscriptionQueue, _ recordings: [TranscriptionRecording], wakes: Calls) async {
    do {
        try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    } catch {
        if (error as? TranscriptSaveRefusal) != .notEnoughSpace, (try? await queue.needsCharging()) != false { await wakes.add() }
        return
    }
    if (try? await queue.needsCharging()) == true { await wakes.add() }
}

/// Codex medium 1 and 2, his numbers: 65 MiB free passes the 64 MiB margin, and a 196 KB transcript's
/// save is then refused for space. The refusal uses no attempt and asks for no wake, and no later run
/// starts, nor speech runs again, until that much is free; then it is saved.
@Test func aSaveRefusedForSpaceUsesNoAttemptAndAsksForNoWake() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let space = Space(65 << 20)
    await store.useFreeSpace(reserve: TranscriptStore.freeSpaceReserve, available: { [space] _ in space.bytes })
    let speech = LongSpeech(size: 196_000)
    let calls = Calls()
    let counting = CountingSpeech(inner: speech, calls: calls)
    let queue = AutoTranscriptionQueue(store: store, transcriber: counting) { nil }
    let start = try noon()
    let recordings = [TranscriptionRecording(id: bluebird, start: start, duration: 30, revision: "10:12:3", unreadablePages: [])]
    #expect(try await queue.refresh(recordings) == 1)
    #expect(await store.hasRoomToWrite())
    let wakes = Calls()
    for _ in 0..<4 { await chargingRun(queue, recordings, wakes: wakes) }
    #expect(await wakes.count == 0)
    #expect(await calls.count == 1)
    let status = try await store.autoTranscriptionStatus()
    #expect(status.attempts?[bluebird] == nil && status.queuedCount == 1)
    #expect(try await store.transcript(for: bluebird) == nil)
    #expect(await !store.hasRoomToWrite())

    space.bytes = 1 << 40
    #expect(try await queue.needsCharging())
    try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(await calls.count == 2)
    #expect(try await store.transcript(for: bluebird)?.segments.count == 1_633)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

private struct CountingSpeech: Transcriber {
    let inner: LongSpeech
    let calls: Calls
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        await calls.add()
        return try await inner.transcribe(audioURL: audioURL, recordingID: recordingID, recordingStart: recordingStart,
                                          progress: progress)
    }
}

/// Codex medium 2: with the projection stamp gone, a rebuild every read needs is refused for space.
/// Charging runs ask for no wake and write nothing; once space returns the run rebuilds and saves.
@Test func aRefusedRebuildAsksForNoWake() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try await library(in: directory)
    let start = try noon()
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    let space = Space(0)
    await store.useFreeSpace(reserve: TranscriptStore.freeSpaceReserve, available: { [space] _ in space.bytes })
    // Room for a run to start (the margin and the search database), not for the rebuild.
    space.bytes = TranscriptStore.freeSpaceReserve + 512
        + Int64(try Data(contentsOf: directory.appending(path: "transcript-search.sqlite3")).count)
    #expect(await store.hasRoomToWrite())
    let calls = Calls()
    let queue = AutoTranscriptionQueue(store: store, transcriber: CountingSpeech(inner: LongSpeech(size: 160), calls: calls)) { nil }
    let recordings = [TranscriptionRecording(id: "dev:1:e1:90:0", start: start.addingTimeInterval(oneDay), duration: 30,
                                             revision: "90:92:3", unreadablePages: [])]
    let before = try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted()
    // Asked before any run: the rebuild finding the days to summarise needs is refused, so no wake.
    #expect(try await !queue.needsCharging())
    let wakes = Calls()
    for _ in 0..<4 { await chargingRun(queue, recordings, wakes: wakes) }
    #expect(await wakes.count == 0)
    #expect(await calls.count == 0)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted() == before)
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-projections").path))

    space.bytes = 1 << 40
    try await queue.run(recordings, deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(await calls.count == 1)
    #expect(try await store.transcript(for: "dev:1:e1:90:0") != nil)
    #expect(Set(try await store.search("Osprey").map(\.recordingID)) == [osprey])
}

/// Codex medium 3: a summary save checks its own space before the day read that can rebuild, so a
/// refused summary never follows a rebuild's writes.
@Test func aSummaryRefusedForSpaceNeverStartsARebuild() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try await library(in: directory)
    let shown = try await store.transcriptDay("2026-12-01")
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    let space = Space(1 << 40)
    await store.useFreeSpace(reserve: 0, available: { [space] _ in space.bytes })
    // Room for the rebuild (a few KB of records), not for a 120 KB summary's estimate.
    let note = String(repeating: "Synthetic summary words. ", count: 4_800)
    space.bytes = 300_000 + Int64(try Data(contentsOf: directory.appending(path: "transcript-search.sqlite3")).count)
    let before = try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted()
    let stamp = directory.appending(path: ".transcript-projections")
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) {
        try await store.saveSummary(DailySummary(engine: .extractive, text: note), for: shown)
    }
    #expect(!FileManager.default.fileExists(atPath: stamp.path))
    #expect(try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted() == before)
    space.bytes = 1 << 40
    #expect(try await store.saveSummary(DailySummary(engine: .extractive, text: note), for: shown))
    #expect(Set(try await store.search("Osprey").map(\.recordingID)) == [osprey])
}

/// Codex medium 4: the queue's rule that keeps a transcript from more pages than an incomplete read
/// applies only to a saved file naming this recording. One naming another recording is replaced on
/// the first run.
@Test func theQueueRepairsARecordNamingAnotherRecordingOnItsFirstRun() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try noon()
    let other = "dev:1:e1:10:5"
    try await store.save(spoken(bluebird, "Bluebird", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 30, revision: "10:15:6"), wallClockAt: nil)
    try await store.save(spoken(other, "Other", at: start),
                         sourceRevision: RecordingRevision(start: start, duration: 60, revision: "10:20:11"), wallClockAt: nil)
    try Data(contentsOf: record(containing: "Other 0", in: directory)).write(to: record(containing: "Bluebird 0", in: directory))
    let calls = Calls()
    let queue = AutoTranscriptionQueue(store: store, transcriber: CountingSpeech(inner: LongSpeech(size: 160), calls: calls)) { nil }
    // Grown to page 16, page 17 unreadable: an incomplete read of the other recording's 10 to 20.
    let grown = TranscriptionRecording(id: bluebird, start: start, duration: 35, revision: "10:16:7", unreadablePages: [17...17])
    #expect(try await queue.pending(in: [grown]).map(\.id) == [bluebird])
    try await queue.run([grown], deadline: Date().addingTimeInterval(30)) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(await calls.count == 1)
    let saved = try await store.transcript(for: bluebird)
    #expect(saved?.recordingID == bluebird && saved?.segments.first?.text.hasPrefix("synthetic") == true)
    #expect(try await store.autoTranscriptionStatus().queuedCount == 0)
}

/// Gemini, round 17: a save looks at free space again after the rebuild a read needed, so the space
/// that rebuild used is counted. Here the rebuild leaves too little: the save is refused before it
/// writes, and the rebuilt library keeps everything.
@Test func aSaveLooksAgainAfterTheRebuildItNeeded() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try await library(in: directory)
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    let space = Space(1 << 40)
    await store.useFreeSpace(reserve: 0, available: { [space] _ in space.bytes })
    await store.useWriteHook { step in if step == .stamp { space.bytes = 1_000 } }
    await #expect(throws: TranscriptSaveRefusal.notEnoughSpace) { try await store.save(spoken(bluebird, "Wren", at: noon())) }
    await store.useWriteHook(nil)
    let records = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "recordings").path)
    #expect(!records.contains { $0.hasSuffix(".saving") })
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ".transcript-exports-stale").path))
    space.bytes = 1 << 40
    #expect(try await expectRecovered(directory, store: store, "after the refused save") == "Bluebird")
}
