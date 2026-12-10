import CryptoKit
import Foundation
@testable import PendantTranscripts
import Testing

// Issue #37: the transcript store survives a full disk and a kill at every write step. Each case seeds
// a library, runs one operation over the real store with a fault injected at one checkpoint (a step
// that changes a file), relaunches by opening a new store, and checks that every committed word is
// still found, that search rebuilds from the JSON, and that only the store's own files exist.
// Synthetic data only.

/// A simulated kill: the library was copied as it stood at this step, as a killed process leaves it.
struct SimulatedKill: Error {}

enum InjectedFault: String, Sendable {
    /// ENOSPC at the step and every later one, until the disk is freed.
    case fullDisk
    /// The library is copied at the step, and every later step stops.
    case kill
}

/// Counts the store's checkpoints and injects the fault at the chosen one.
final class FaultPlan: @unchecked Sendable {
    private let lock = NSLock()
    private let target: Int?
    private let fault: InjectedFault
    private let library: URL
    private let killedCopy: URL
    private var count = 0
    private var tripped = false
    private var freed = false
    private var recorded: [String] = []
    private var trippedAt: String?
    private var trippedIndex: Int?

    init(target: Int?, fault: InjectedFault, library: URL, killedCopy: URL) {
        self.target = target
        self.fault = fault
        self.library = library
        self.killedCopy = killedCopy
    }

    var steps: [String] { lock.withLock { recorded } }
    var firedStep: String? { lock.withLock { trippedAt } }
    var firedIndex: Int? { lock.withLock { trippedIndex } }

    func check(_ step: String) throws {
        try lock.withLock {
            defer { count += 1 }
            recorded.append(step)
            guard !freed else { return }
            if tripped { throw injected }
            guard count == target else { return }
            tripped = true
            trippedAt = step
            trippedIndex = count
            if fault == .kill { try FileManager.default.copyItem(at: library, to: killedCopy) }
            throw injected
        }
    }

    /// The disk has room again.
    func free() { lock.withLock { freed = true } }

    private var injected: any Error {
        if fault == .fullDisk { return POSIXError(.ENOSPC) }
        return SimulatedKill()
    }
}

enum StoreOperation: String, CaseIterable, Sendable {
    case saveNew, saveReplacement, saveSummary, rebuild, statusWrite, queueRun, upgrade
    /// The first read after a kill left a staging index from a rebuild and a hot journal on the index.
    case recoverAfterKill
    /// The first read when the index is not a database and SQLite files are left beside it.
    case recoverUnreadableIndex

    /// Words that exist only in the index survive: false only when that index can't be read at all.
    var keepsIndexOnlyWords: Bool { self != .recoverUnreadableIndex }

    /// The step after which the operation's own words are in JSON, so a relaunch must find them.
    var commitStep: String? {
        switch self {
        case .saveNew, .saveReplacement, .queueRun: "save.record.write"
        case .saveSummary: "summary.write"
        default: nil
        }
    }

    var seedsDayOneSummary: Bool { self != .saveReplacement && self != .upgrade }
}

let faultDay1 = "2026-12-01", faultDay2 = "2026-12-02", faultDay4 = "2026-12-04"

func faultDate(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

func faultWords(_ id: String, _ text: String, at start: Date) -> Transcript {
    Transcript(recordingID: id, recordingStart: start, segments: [TranscriptSegment(startOffset: 0, endOffset: 5, text: text)],
               engine: .speechAnalyzer, localeIdentifier: "en_US")
}

func recordFile(_ library: URL, _ id: String) -> URL {
    let name = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    return library.appending(path: "recordings/\(name).json")
}

/// Two recordings with JSON, a summary for the first day, and "ghost", whose JSON is gone while the
/// index still holds its words. `main`'s next rebuild drops those words.
func seedLibrary(_ library: URL) async throws {
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(faultWords("alpha", "Amber lantern synthetic words.", at: faultDate("2026-12-01T12:00:00Z")))
    try await store.save(faultWords("bravo", "Cobalt harbor synthetic words.", at: faultDate("2026-12-02T12:00:00Z")))
    try await store.save(faultWords("ghost", "Ghostly orchard synthetic words.", at: faultDate("2026-12-03T12:00:00Z")))
    let day = try await store.transcriptDay(faultDay1)
    try #require(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic amber summary."), for: day))
    try FileManager.default.removeItem(at: recordFile(library, "ghost"))
}

/// The library as `main` left it: its index schema (copied from `main`'s `TranscriptIndex.createSchema`)
/// and stamp, with alpha and bravo in JSON and "ghost" only in the index, with a source revision.
func seedMainLibrary(_ library: URL) async throws {
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(faultWords("alpha", "Amber lantern synthetic words.", at: faultDate("2026-12-01T12:00:00Z")))
    try await store.save(faultWords("bravo", "Cobalt harbor synthetic words.", at: faultDate("2026-12-02T12:00:00Z")))
    let database = library.appending(path: "transcript-search.sqlite3")
    try FileManager.default.removeItem(at: database)
    let db = try SQLiteDatabase(url: database)
    try db.execute("CREATE TABLE recordings (id TEXT NOT NULL UNIQUE, revision TEXT)")
    try db.execute("""
        CREATE TABLE transcript_days (
            recording_id TEXT NOT NULL,
            day TEXT NOT NULL,
            PRIMARY KEY (recording_id, day)
        )
        """)
    try db.execute("CREATE INDEX days_by_date ON transcript_days (day)")
    try db.execute("CREATE VIRTUAL TABLE transcript_fts USING fts5(body, anchors UNINDEXED, tokenize='unicode61')")
    try db.execute("CREATE VIRTUAL TABLE summary_fts USING fts5(day UNINDEXED, body, tokenize='unicode61')")
    let revision = String(decoding: try JSONEncoder().encode(RecordingRevision(start: faultDate("2026-12-03T12:00:00Z"),
                                                                                duration: 5, revision: "r1")), as: UTF8.self)
    let rows: [(String, String, String, String?)] = [("alpha", faultDay1, "Amber lantern synthetic words.", nil),
                ("bravo", faultDay2, "Cobalt harbor synthetic words.", nil),
                ("ghost", "2026-12-03", "Ghostly orchard synthetic words.", revision)]
    for (id, day, body, revision) in rows {
        if let revision {
            try db.execute("INSERT INTO recordings (id, revision) VALUES (?, ?)", [id, revision])
        } else {
            try db.execute("INSERT INTO recordings (id) VALUES (?)", [id])
        }
        try db.execute("INSERT INTO transcript_days (recording_id, day) VALUES (?, ?)", [id, day])
        try db.execute("""
            INSERT INTO transcript_fts (rowid, body, anchors)
            SELECT rowid, ?, '[{"byteOffset":0,"seconds":0}]' FROM recordings WHERE id = ?
            """, [body, id])
    }
    try Data("3 GMT".utf8).write(to: library.appending(path: ".transcript-projections"))
}

/// Copy `source` while a transaction on its index has spilled pages into the database file, so the
/// copy holds a hot journal: what a kill in the middle of an index write leaves. The transaction deletes
/// every word, so a copy that skipped the rollback would lose them. Returns whether the database file
/// in the copy differs from before the transaction (the journal is genuinely hot).
@discardableResult
func hotJournalCopy(of source: URL, to destination: URL) throws -> Bool {
    let url = source.appending(path: "transcript-search.sqlite3")
    let before = try Data(contentsOf: url)
    let db = try SQLiteDatabase(url: url)
    try db.execute("PRAGMA cache_size = 1")
    try db.execute("BEGIN IMMEDIATE")
    try db.execute("DELETE FROM transcript_fts")
    try db.execute("CREATE TABLE junk (x TEXT)")
    let filler = String(repeating: "synthetic filler ", count: 256)
    for _ in 0..<300 { try db.execute("INSERT INTO junk (x) VALUES (?)", [filler]) }
    try db.flushCache()
    try FileManager.default.copyItem(at: source, to: destination)
    try db.execute("ROLLBACK")
    return (try? Data(contentsOf: destination.appending(path: "transcript-search.sqlite3"))) != before
}

/// `seedLibrary`, then a rebuild killed before its commit (leaving the staging index and the stamp
/// missing), then a kill in the middle of an index write (a hot journal).
func seedAfterKill(_ library: URL) async throws {
    let root = library.deletingLastPathComponent()
    let healthy = root.appending(path: "healthy", directoryHint: .isDirectory)
    let staged = root.appending(path: "staged", directoryHint: .isDirectory)
    defer {
        try? FileManager.default.removeItem(at: healthy)
        try? FileManager.default.removeItem(at: staged)
    }
    try await seedLibrary(healthy)
    let store = try TranscriptStore(directory: healthy, timeZone: .gmt)
    await store.setCheckpoint { step in
        guard step == "rebuild.staging.commit" else { return }
        try FileManager.default.copyItem(at: healthy, to: staged)
        throw SimulatedKill()
    }
    _ = try? await store.rebuild()
    try #require(FileManager.default.fileExists(atPath: staged.appending(path: "transcript-search.sqlite3.rebuild").path))
    try hotJournalCopy(of: staged, to: library)
    try #require(FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3-journal").path))
}

/// `seedLibrary`, then the index replaced by bytes that are not a database, with SQLite files and a
/// staging index left beside it and the stamp missing.
func seedUnreadableIndex(_ library: URL) async throws {
    try await seedLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    try Data(repeating: 0x5A, count: 8_192).write(to: database)
    try Data(repeating: 0x5A, count: 512).write(to: library.appending(path: "transcript-search.sqlite3-wal"))
    try Data(repeating: 0x5A, count: 512).write(to: library.appending(path: "transcript-search.sqlite3-shm"))
    try Data("not an index".utf8).write(to: library.appending(path: "transcript-search.sqlite3.rebuild"))
    try FileManager.default.removeItem(at: library.appending(path: ".transcript-projections"))
}

func seed(_ operation: StoreOperation, _ library: URL) async throws {
    switch operation {
    case .upgrade: try await seedMainLibrary(library)
    case .recoverAfterKill: try await seedAfterKill(library)
    case .recoverUnreadableIndex: try await seedUnreadableIndex(library)
    default: try await seedLibrary(library)
    }
}

struct EchoSpeech: Transcriber {
    func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
        .transcribed(faultWords(recordingID, "Echo valley synthetic words.", at: recordingStart))
    }
}

func performOperation(_ operation: StoreOperation, on store: TranscriptStore) async throws {
    switch operation {
    case .saveNew:
        try await store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    case .saveReplacement:
        try await store.save(faultWords("alpha", "Bright copper synthetic words.", at: faultDate("2026-12-02T15:00:00Z")))
    case .saveSummary:
        let day = try await store.transcriptDay(faultDay2)
        guard try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic cobalt summary."), for: day) else {
            throw CocoaError(.coderInvalidValue)
        }
    case .rebuild:
        try await store.rebuild()
    case .statusWrite:
        var status = try await store.autoTranscriptionStatus()
        status.queuedCount = 7
        try await store.saveStatus(status)
    case .queueRun:
        let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
        let echo = TranscriptionRecording(id: "echo", start: faultDate("2026-12-04T09:00:00Z"), duration: 5, revision: "e1")
        try await queue.run([echo], deadline: .now + 60) { _ in URL(fileURLWithPath: "/synthetic.wav") }
        guard try await store.transcript(for: "echo") != nil else { throw CocoaError(.fileWriteUnknown) }
    case .upgrade, .recoverAfterKill, .recoverUnreadableIndex:
        _ = try await store.search("cobalt harbor")
    }
}

func isFound(_ phrase: String, in store: TranscriptStore) async throws -> Bool {
    try await !store.search(phrase).isEmpty
}

/// Every word committed before the operation, and the operation's own words when it succeeded.
/// With `withIndexOnly` false, only words that have JSON.
func expectCommittedWords(_ operation: StoreOperation, in store: TranscriptStore, succeeded: Bool,
                          withIndexOnly: Bool = true, _ label: Comment) async throws {
    #expect(try await isFound("cobalt harbor", in: store), label)
    if withIndexOnly && operation.keepsIndexOnlyWords { #expect(try await isFound("ghostly orchard", in: store), label) }
    let amber = try await isFound("amber lantern", in: store)
    if operation == .saveReplacement {
        let bright = try await isFound("bright copper", in: store)
        #expect(amber != bright, label)
        if succeeded { #expect(bright, label) }
    } else {
        #expect(amber, label)
    }
    guard succeeded else { return }
    switch operation {
    case .saveNew: #expect(try await isFound("dusky meadow", in: store), label)
    case .queueRun: #expect(try await isFound("echo valley", in: store), label)
    case .saveSummary: #expect(try await store.searchSummaries("cobalt summary").map(\.day) == [faultDay2], label)
    default: break
    }
}

/// Only files the store writes: `main`'s files and the rebuild's staging index.
func expectOnlyStoreFiles(in library: URL, _ label: Comment) throws {
    let allowed: [Regex<Substring>] = [
        /recordings\/[0-9a-f]{64}\.json/, /transcripts\/[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/,
        /summaries\/[0-9]{4}-[0-9]{2}-[0-9]{2}\.json/, /transcript-search\.sqlite3(?:-journal|-wal|-shm)?/,
        /transcript-search\.sqlite3\.rebuild(?:-journal)?/, /\.transcript-projections/, /auto-transcription\.json/,
    ]
    for path in FileManager.default.subpaths(atPath: library.path) ?? [] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: library.appending(path: path).path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { continue }
        #expect(allowed.contains { path.wholeMatch(of: $0) != nil }, "\(label): unexpected file \(path)")
    }
}

/// Relaunch on `library` and check it fully: committed words, readable days, a rebuild from the JSON,
/// no phantom days, a summary pass that finishes, and the JSON alone holding every word it should.
func expectRecovered(_ operation: StoreOperation, at library: URL, succeeded: Bool, _ label: Comment) async throws {
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await expectCommittedWords(operation, in: store, succeeded: succeeded, label)
    _ = try await store.transcriptDay(faultDay1)
    _ = try await store.transcriptDay(faultDay2)
    if operation.seedsDayOneSummary {
        #expect(try await store.searchSummaries("amber summary").map(\.day) == [faultDay1], label)
    }
    let status = try await store.autoTranscriptionStatus()
    if operation == .statusWrite {
        #expect([0, 7].contains(status.queuedCount), label)
        if succeeded { #expect(status.queuedCount == 7, label) }
    }

    // Search rebuilds from the JSON and keeps every committed word, including those only in the index.
    try await store.rebuild()
    try await expectCommittedWords(operation, in: store, succeeded: succeeded, label)
    #expect(try await store.carriedOverRecordings() == (operation.keepsIndexOnlyWords ? ["ghost"] : []), label)
    let days = Set(try await store.daysNeedingSummary() + store.daysWithSummaries())
    #expect(days.isSubset(of: [faultDay1, faultDay2, faultDay4]), label)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try await store.daysNeedingSummary().isEmpty, label)
    try expectOnlyStoreFiles(in: library, label)

    // The JSON alone holds every committed word that has a record.
    try FileManager.default.removeItem(at: library.appending(path: "transcript-search.sqlite3"))
    let fromJSON = try TranscriptStore(directory: library, timeZone: .gmt)
    try await expectCommittedWords(operation, in: fromJSON, succeeded: succeeded, withIndexOnly: false, label)
}

struct FaultOutcome {
    let steps: [String]
    let succeeded: Bool
}

/// One case: seed, run with the fault at checkpoint `target` (none: record the steps), check the store
/// while the disk is still full, then relaunch and check it fully.
func runFaultCase(_ operation: StoreOperation, target: Int?, fault: InjectedFault) async throws -> FaultOutcome {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = root.appending(path: "library", directoryHint: .isDirectory)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    try await seed(operation, library)
    let plan = FaultPlan(target: target, fault: fault, library: library, killedCopy: killed)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await store.setCheckpoint { try plan.check($0) }
    var succeeded = true
    do { try await performOperation(operation, on: store) } catch { succeeded = false }
    let label: Comment = "\(operation.rawValue), \(fault.rawValue) at checkpoint \(target.map { String($0) } ?? "none") (\(plan.firedStep ?? "-"))"
    guard let target else {
        try await expectRecovered(operation, at: library, succeeded: succeeded, label)
        return FaultOutcome(steps: plan.steps, succeeded: succeeded)
    }
    #expect(plan.firedStep != nil, "\(label): checkpoint \(target) never ran")
    // The operation's own words are committed once its JSON write finished before the fault.
    let fired = plan.firedIndex ?? 0
    let wroteJSON = operation.commitStep.map { plan.steps.prefix(fired).contains($0) } ?? false
    switch fault {
    case .fullDisk:
        // A failed write or rebuild keeps search working while the disk is still full, wherever a
        // readable index exists.
        if operation != .recoverUnreadableIndex {
            try await expectCommittedWords(operation, in: store, succeeded: false, label)
        }
        try expectOnlyStoreFiles(in: library, label)
        plan.free()
        try await expectRecovered(operation, at: library, succeeded: succeeded || wroteJSON, label)
    case .kill:
        try expectOnlyStoreFiles(in: killed, label)
        try await expectRecovered(operation, at: killed, succeeded: wroteJSON, label)
    }
    return FaultOutcome(steps: plan.steps, succeeded: succeeded)
}

@Test(arguments: StoreOperation.allCases)
func everyWriteStepSurvivesAFullDiskAndAKill(_ operation: StoreOperation) async throws {
    let dry = try await runFaultCase(operation, target: nil, fault: .fullDisk)
    #expect(dry.succeeded, "\(operation.rawValue) failed without a fault")
    #expect(!dry.steps.isEmpty)
    for target in dry.steps.indices {
        for fault in [InjectedFault.fullDisk, .kill] {
            _ = try await runFaultCase(operation, target: target, fault: fault)
        }
    }
}

/// The checkpoints cover every write each operation makes, in `main`'s order where `main` has the step.
@Test func theHarnessSeesEveryWriteStep() async throws {
    var steps: [StoreOperation: [String]] = [:]
    for operation in [StoreOperation.saveNew, .saveSummary, .rebuild, .statusWrite, .recoverAfterKill, .recoverUnreadableIndex] {
        steps[operation] = try await runFaultCase(operation, target: nil, fault: .fullDisk).steps
    }
    #expect(steps[.saveNew] == ["save.stamp.remove", "save.record.write", "save.index.commit", "export.write", "save.stamp.write"])
    #expect(steps[.saveSummary] == ["summary.stamp.remove", "summary.write", "summary.index.commit", "export.write",
                                    "summary.stamp.write"])
    #expect(steps[.rebuild] == ["rebuild.stamp.remove", "rebuild.staging.write", "rebuild.staging.commit", "rebuild.swap",
                                "export.write", "export.write", "rebuild.export.remove", "rebuild.stamp.write"])
    #expect(steps[.statusWrite] == ["status.write"])
    // Leftovers from a kill are removed as checkpointed steps, so the sweep faults those removals too.
    #expect(steps[.recoverAfterKill]?.first == "rebuild.staging.remove")
    #expect(steps[.recoverAfterKill]?.contains("rebuild.swap") == true)
    let unreadable = steps[.recoverUnreadableIndex] ?? []
    #expect(unreadable.filter { $0 == "rebuild.staging.remove" }.count == 1)
    #expect(unreadable.filter { $0 == "rebuild.journal.remove" }.count == 2)
}

// MARK: Focused cases for the requirements in #37

/// An index written by `main` with words that exist only there keeps them searchable through the
/// upgrade's rebuild, a later rebuild and a relaunch. The carried recording has no days and no revision,
/// so it never stalls daily notes and automatic transcription can restore its JSON.
@Test func anUpgradeKeepsWordsThatExistOnlyInTheOldIndex() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedMainLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await store.indexedRevisions()["ghost"] == nil)
    #expect(try await store.transcriptDay("2026-12-03").passages.isEmpty)
    #expect(try await store.daysNeedingSummary() == [faultDay1, faultDay2])
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    try await store.rebuild()
    let reopened = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await reopened.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await reopened.search("amber lantern").map(\.recordingID) == ["alpha"])
    #expect(String(decoding: try Data(contentsOf: library.appending(path: ".transcript-projections")), as: UTF8.self) == "4 GMT")
    // Saving the recording again replaces the carried words and ends the carry-over.
    try await reopened.save(faultWords("ghost", "Restored orchard synthetic words.", at: faultDate("2026-12-03T12:00:00Z")))
    #expect(try await reopened.carriedOverRecordings().isEmpty)
    #expect(try await reopened.search("ghostly orchard").isEmpty)
    #expect(try await reopened.search("restored orchard").map(\.recordingID) == ["ghost"])
    try await reopened.rebuild()
    #expect(try await reopened.search("restored orchard").map(\.recordingID) == ["ghost"])
}

/// Codex 3: a record that cannot be read for now (here, no permission) stops the rebuild and is tried
/// again later. The index in place keeps serving search and days, and no words are carried over for it.
@Test func anUnreadableRecordStopsTheRebuildAndKeepsTheIndex() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: alpha.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: alpha.path) }
    try #require((try? Data(contentsOf: alpha)) == nil, "Running as a user who can read any file")
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await #expect(throws: (any Error).self) { try await store.rebuild() }
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("ghostly orchard", in: store))
    #expect(try await store.transcriptDay(faultDay2).passages.map(\.text) == ["Cobalt harbor synthetic words."])
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: ".transcript-projections").path))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: alpha.path)
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await store.transcriptDay(faultDay1).passages.map(\.text) == ["Amber lantern synthetic words."])
}

/// Codex 3, 5 and Gemini 5: a record that reads in full but does not decode (including bytes that are not
/// UTF-8 inside a key), or names another recording, is skipped by the rebuild. Its words stay searchable
/// from the index, and it never feeds a day, a summary or an export.
@Test(arguments: ["not json", "invalid utf-8 key", "names another recording"])
func anInvalidRecordIsSkippedAndItsWordsKept(_ damage: String) async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    switch damage {
    case "not json":
        try Data("{\"recordingID\":".utf8).write(to: alpha)
    case "invalid utf-8 key":
        var bytes = Array(#"{"recordingID":"alpha","segm"#.utf8)
        bytes += [0xFF, 0xFE]
        bytes += Array(#"ents":[]}"#.utf8)
        try Data(bytes).write(to: alpha)
    default:
        let text = try String(contentsOf: alpha, encoding: .utf8)
        try Data(text.replacingOccurrences(of: #""alpha""#, with: #""bravo""#).utf8).write(to: alpha)
    }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["alpha", "ghost"])
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await store.search("cobalt harbor").map(\.recordingID) == ["bravo"])
    #expect(try await store.transcriptDay(faultDay1).passages.isEmpty)
    #expect(try await store.daysNeedingSummary() == [faultDay2])
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcripts/\(faultDay1).md").path))
    // A rebuild leaves the day's summary file in place; only a save removes a summary that no longer matches.
    #expect(FileManager.default.fileExists(atPath: library.appending(path: "summaries/\(faultDay1).json").path))
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try await store.daysNeedingSummary().isEmpty)
}

/// Bytes that are not UTF-8 are refused before the JSON decoder sees them, on every read.
@Test func readsRefuseBytesThatAreNotUTF8() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    try Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]).write(to: recordFile(library, "alpha"))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await #expect(throws: CocoaError.self) { try await store.transcript(for: "alpha") }
    await #expect(throws: CocoaError.self) { try await store.snapshot(for: "alpha") }
    #expect(TranscriptStore.isUTF8(Data("Crème brûlée ☀️".utf8)))
    #expect(!TranscriptStore.isUTF8(Data([0xC3])))
}

/// A truncated index can't be read back, so a rebuild recovers every word from the JSON instead of
/// failing forever.
@Test func aTruncatedIndexIsRebuiltFromTheJSON() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    let size = try #require(try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int)
    let handle = try FileHandle(forWritingTo: database)
    try handle.truncate(atOffset: UInt64(size / 2 + 100))
    try handle.close()
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("cobalt harbor", in: store))
    #expect(try await store.transcriptDay(faultDay1).summary?.text == "Synthetic amber summary.")
    // SQLITE_IOERR_SHORT_READ (522) means a truncated file; other I/O errors may pass.
    #expect(SQLiteFailure(detail: "", code: 522).meansUnreadableIndex)
    #expect(!SQLiteFailure(detail: "", code: 10).meansUnreadableIndex)
    #expect(!SQLiteFailure(detail: "", code: 266).meansUnreadableIndex)
}

/// Overwrite the next-page pointer of every overflow page holding `marker`, so reading that row fails
/// as damaged while the rest of the database reads.
func damageOverflowPages(of database: URL, containing marker: String) throws -> Int {
    var bytes = [UInt8](try Data(contentsOf: database))
    let raw = Int(bytes[16]) << 8 | Int(bytes[17])
    let pageSize = raw == 1 ? 65_536 : raw
    let needle = Array(marker.utf8)
    var damaged = 0
    for start in stride(from: pageSize, to: bytes.count, by: pageSize) where bytes[start] == 0 {
        let page = bytes[start..<min(start + pageSize, bytes.count)]
        guard page.indices.contains(where: { index in
            index + needle.count <= page.endIndex && Array(page[index..<index + needle.count]) == needle
        }) else { continue }
        for offset in 0..<4 { bytes[start + offset] = 0xFF }
        damaged += 1
    }
    try Data(bytes).write(to: database)
    return damaged
}

/// Codex review round 1: a damaged row in the old index loses only that recording. The upgrade keeps
/// every other recording that exists only in the index.
@Test func aDamagedRowLosesOnlyThatRecording() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedMainLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    do {
        let db = try SQLiteDatabase(url: database)
        let marker = "zebraquartz "
        let rows = [("silver", "Silver kettle synthetic words."), ("velvet", "Velvet compass synthetic words."),
                    ("damaged", String(repeating: marker, count: 2_000))]
        for (id, body) in rows {
            try db.execute("INSERT INTO recordings (id) VALUES (?)", [id])
            try db.execute("""
                INSERT INTO transcript_fts (rowid, body, anchors)
                SELECT rowid, ?, '[{"byteOffset":0,"seconds":0}]' FROM recordings WHERE id = ?
                """, [body, id])
        }
    }
    #expect(try damageOverflowPages(of: database, containing: "zebraquartz zebraquartz") > 0)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await store.search("silver kettle").map(\.recordingID) == ["silver"])
    #expect(try await store.search("velvet compass").map(\.recordingID) == ["velvet"])
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await store.carriedOverRecordings() == ["ghost", "silver", "velvet"])
    #expect(try await store.search("zebraquartz").isEmpty)
}

/// A real hot journal: a kill while an index transaction had already written pages into the database.
/// The relaunched store's reads roll it back, so no word is lost and the index is intact.
@Test func aHotJournalFromAKillIsRolledBack() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let healthy = root.appending(path: "healthy", directoryHint: .isDirectory)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    try await seedLibrary(healthy)
    #expect(try hotJournalCopy(of: healthy, to: killed), "the transaction never spilled into the database file")
    try #require(FileManager.default.fileExists(atPath: killed.appending(path: "transcript-search.sqlite3-journal").path))
    let store = try TranscriptStore(directory: killed, timeZone: .gmt)
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("cobalt harbor", in: store))
    #expect(try await isFound("ghostly orchard", in: store))
    let db = try SQLiteDatabase(url: killed.appending(path: "transcript-search.sqlite3"))
    #expect(throws: (any Error).self) { try db.execute("SELECT 1 FROM junk") }
    var integrity = ""
    try db.query("PRAGMA integrity_check") { integrity = SQLiteDatabase.text($0, 0) }
    #expect(integrity == "ok")
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["ghost"])
}

/// Codex review round 1: automatic transcription restores a recording whose JSON is damaged or names
/// another recording; the public read still throws for it, as on `main`.
@Test(arguments: ["not json", "names another recording"])
func automaticTranscriptionRestoresADamagedRecord(_ damage: String) async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    if damage == "not json" {
        try Data("{\"recordingID\":".utf8).write(to: alpha)
    } else {
        let text = try String(contentsOf: alpha, encoding: .utf8)
        try Data(text.replacingOccurrences(of: #""alpha""#, with: #""bravo""#).utf8).write(to: alpha)
    }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["alpha", "ghost"])
    let recording = TranscriptionRecording(id: "alpha", start: faultDate("2026-12-01T12:00:00Z"), duration: 5, revision: "a1")
    let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
    #expect(try await queue.pending(in: [recording]).map(\.id) == ["alpha"])
    try await queue.run([recording], deadline: .now + 60) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    let restored = try #require(try await store.transcript(for: "alpha"))
    #expect(restored.recordingID == "alpha")
    #expect(restored.segments.map(\.text) == ["Echo valley synthetic words."])
    #expect(restored.sourceRevision == recording.source)
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await store.search("echo valley").map(\.recordingID) == ["alpha"])
    #expect(try await store.autoTranscriptionStatus().lastFailure == nil)
    #expect(try await queue.pending(in: [recording]).isEmpty)
}

/// A manual transcript saved while the queue worked wins over the queue's, even when the queue read a
/// damaged file; a file that can't be read now throws instead of being replaced.
@Test func aManualTranscriptSavedMeanwhileWinsOverTheQueue() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    try Data("{\"recordingID\":".utf8).write(to: alpha)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let read = try await store.automaticRead(for: "alpha")
    #expect(read.transcript == nil)
    #expect(read.version != nil)
    let start = faultDate("2026-12-01T12:00:00Z")
    try await store.save(faultWords("alpha", "Manual lantern synthetic words.", at: start))
    let recording = TranscriptionRecording(id: "alpha", start: start, duration: 5, revision: "a1")
    #expect(try await !store.saveAutomatically(faultWords("alpha", "Echo valley synthetic words.", at: start),
                                               recording: recording, replacing: read))
    #expect(try await store.transcript(for: "alpha")?.segments.map(\.text) == ["Manual lantern synthetic words."])
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: alpha.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: alpha.path) }
    await #expect(throws: (any Error).self) { try await store.automaticRead(for: "alpha") }
}

final class SpaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64
    init(_ bytes: Int64) { self.bytes = bytes }
    var value: Int64 {
        get { lock.withLock { bytes } }
        set { lock.withLock { bytes = newValue } }
    }
}

/// Codex review round 1: with room for less than a second copy of the index, the rebuild is refused
/// before it writes anything. Search keeps working on the index in place, the rebuild is not retried
/// on every call, charging asks for no wake, and the rebuild runs once space is freed.
@Test func aRebuildThatDoesNotFitWaitsForSpace() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    let stamp = library.appending(path: ".transcript-projections")
    try FileManager.default.removeItem(at: stamp)
    let size = try #require(try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int)
    let space = SpaceBox(Int64(size + size / 2))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await store.setFreeSpace { space.value }
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("ghostly orchard", in: store))
    #expect(await store.rebuildAttempts == 1)
    for _ in 0..<5 {
        _ = try await store.search("cobalt harbor")
        _ = try await store.daysNeedingSummary()
        _ = try await store.transcriptDay(faultDay2)
    }
    #expect(await store.rebuildAttempts == 1)
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3.rebuild").path))
    #expect(!FileManager.default.fileExists(atPath: stamp.path))
    #expect(await store.isWaitingForSpace())
    let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
    #expect(try await !queue.needsCharging())
    // Saves still work on the index in place and leave the stamp missing.
    try await store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    #expect(try await isFound("dusky meadow", in: store))
    #expect(!FileManager.default.fileExists(atPath: stamp.path))
    #expect(await store.rebuildAttempts == 1)

    space.value = 1 << 40
    #expect(try await isFound("ghostly orchard", in: store))
    #expect(await store.rebuildAttempts == 2)
    #expect(FileManager.default.fileExists(atPath: stamp.path))
    #expect(await !store.isWaitingForSpace())
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await queue.needsCharging())
}

/// A rebuild that fails partway removes its partial index, so the space it took is free again.
@Test func aFailedRebuildRemovesItsPartialIndex() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await store.setCheckpoint { step in if step == "rebuild.staging.commit" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) { try await store.rebuild() }
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3.rebuild").path))
    #expect(await store.isWaitingForSpace())
    #expect(try await isFound("amber lantern", in: store))
}
