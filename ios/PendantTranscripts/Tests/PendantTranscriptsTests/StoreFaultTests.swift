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
    /// A queue run that replaces alpha's damaged JSON, moving it aside first.
    case restoreDamaged

    /// Words that exist only in the index survive: false only when that index can't be read at all.
    var keepsIndexOnlyWords: Bool { self != .recoverUnreadableIndex }

    /// The step after which the operation's own words are in JSON, so a relaunch must find them.
    var commitStep: String? {
        switch self {
        case .saveNew, .saveReplacement, .queueRun, .restoreDamaged: "save.record.write"
        case .saveSummary: "summary.write"
        default: nil
        }
    }

    var seedsDayOneSummary: Bool { ![StoreOperation.saveReplacement, .upgrade, .restoreDamaged].contains(self) }

    /// What a rebuild after the operation carries over.
    func carriedOver(succeeded: Bool) -> [String] {
        switch self {
        case .recoverUnreadableIndex: []
        case .restoreDamaged: succeeded ? ["ghost"] : ["alpha", "ghost"]
        default: ["ghost"]
        }
    }
}

let damagedBytes = Data("{\"recordingID\":".utf8)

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

/// `seedLibrary`, then alpha's JSON damaged at rest and a rebuild, so alpha's words are carried over.
func seedDamagedRecord(_ library: URL) async throws {
    try await seedLibrary(library)
    try damagedBytes.write(to: recordFile(library, "alpha"))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    try #require(try await store.carriedOverRecordings() == ["alpha", "ghost"])
}

func seed(_ operation: StoreOperation, _ library: URL) async throws {
    switch operation {
    case .upgrade: try await seedMainLibrary(library)
    case .recoverAfterKill: try await seedAfterKill(library)
    case .recoverUnreadableIndex: try await seedUnreadableIndex(library)
    case .restoreDamaged: try await seedDamagedRecord(library)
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
    case .restoreDamaged:
        let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
        let alpha = TranscriptionRecording(id: "alpha", start: faultDate("2026-12-01T12:00:00Z"), duration: 5, revision: "a1")
        try await queue.run([alpha], deadline: .now + 60) { _ in URL(fileURLWithPath: "/synthetic.wav") }
        guard try await store.transcript(for: "alpha")?.segments.map(\.text) == ["Echo valley synthetic words."] else {
            throw CocoaError(.fileWriteUnknown)
        }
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
    if operation == .restoreDamaged {
        // Alpha's old words exist only in the index; the restored transcript replaces them.
        let echo = try await isFound("echo valley", in: store)
        if withIndexOnly { #expect(amber != echo, label) }
        if succeeded { #expect(echo, label) }
    } else if operation == .saveReplacement {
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

/// Only files the store writes: `main`'s files, the rebuild's staging index and damaged records moved
/// aside.
func expectOnlyStoreFiles(in library: URL, _ label: Comment) throws {
    let allowed: [Regex<Substring>] = [
        /recordings\/[0-9a-f]{64}\.json/, /recordings-damaged\/[0-9a-f]{64}\.[0-9a-f]{64}\.json/, /transcripts\/[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/,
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

/// Ask's passage index (phase 3a) against the JSON. When the index reports itself complete, every record
/// that decodes under its own name has exactly its passages (offsets, days, starts and words, so no stale
/// offsets after a replacement), and each is found by its words. A recording whose JSON went missing
/// at rest keeps its passages until the next rebuild, as it keeps its words; after a rebuild (`exact`)
/// no other recording has any, so words carried over stay in phrase search only. With
/// `requireComplete`, the index must be complete.
func expectPassagesMatchJSON(_ library: URL, in store: TranscriptStore, requireComplete: Bool, exact: Bool = false,
                             before: [String: Transcript] = [:], _ label: Comment) async throws {
    let probe = try await store.passages(ofRecording: "", ordinals: 0...0)
    if requireComplete { #expect(probe.complete, "\(label): the passage index is not complete") }
    // Complete exactly when the projections are current (review F8 b).
    let stamp = (try? Data(contentsOf: library.appending(path: ".transcript-projections"))).map { String(decoding: $0, as: UTF8.self) }
    #expect(probe.complete == (stamp == "5 GMT"), "\(label): complete \(probe.complete) with stamp \(stamp ?? "none")")
    let now = decodableTranscripts(library)
    try await expectPassagesAgreeWithTheWords(library, in: store, now: now, before: before, label)
    guard probe.complete else { return }
    var expected: [String: [PassageRow]] = [:]
    for (id, transcript) in now { expected[id] = await store.passageRows(in: transcript) }
    let withPassages = try await store.passageRecordingIDs()
    let fromJSON = Set(expected.filter { !$0.value.isEmpty }.keys)
    if exact {
        #expect(withPassages == fromJSON, "\(label): passages for \(withPassages), JSON for \(fromJSON)")
    } else {
        #expect(fromJSON.isSubset(of: withPassages), "\(label): passages for \(withPassages), JSON for \(fromJSON)")
    }
    for (id, rows) in expected {
        let read = try await store.passages(ofRecording: id, ordinals: 0...Int.max)
        #expect(read.passages.map {
            PassageRow(ordinal: $0.ordinal, startOffset: $0.startOffset, endOffset: $0.endOffset, day: $0.day, date: $0.date,
                       text: $0.text)
        } == rows, "\(label): \(id)'s passages differ from its JSON")
        for row in rows {
            let found = try await store.passages(matchingAny: [row.text], limit: 50).passages
            #expect(found.contains { $0.recordingID == id && $0.ordinal == row.ordinal }, "\(label): \(row.text) not found")
        }
    }
}

/// Every record that reads and decodes under its own name, by recording ID.
func decodableTranscripts(_ library: URL) -> [String: Transcript] {
    var result: [String: Transcript] = [:]
    let files = (try? FileManager.default.contentsOfDirectory(at: library.appending(path: "recordings"),
                                                              includingPropertiesForKeys: nil)) ?? []
    for url in files where url.pathExtension == "json" {
        guard let data = try? Data(contentsOf: url), let transcript = try? TranscriptStore.decode(Transcript.self, from: data),
              recordFile(library, transcript.recordingID).lastPathComponent == url.lastPathComponent else { continue }
        result[transcript.recordingID] = transcript
    }
    return result
}

/// Review F8 (b): whether or not the passage index is complete, each recording's passages are exactly
/// the passages of its transcript before the operation or after it, never a mix, and say the same words
/// as the phrase-search index holds for it.
func expectPassagesAgreeWithTheWords(_ library: URL, in store: TranscriptStore, now: [String: Transcript],
                                     before: [String: Transcript], _ label: Comment) async throws {
    let database = library.appending(path: "transcript-search.sqlite3")
    guard FileManager.default.fileExists(atPath: database.path),
          try TranscriptIndex(url: database, create: false).hasPassageTables() else { return }
    var words: [String: String] = [:]
    try SQLiteDatabase(url: database, create: false).query(
        "SELECT r.id, f.body FROM recordings r JOIN transcript_fts f ON f.rowid = r.rowid") {
        words[SQLiteDatabase.text($0, 0)] = SQLiteDatabase.text($0, 1)
    }
    for id in try await store.passageRecordingIDs() {
        let rows = try await store.passages(ofRecording: id, ordinals: 0...Int.max).passages
        #expect(rows.map(\.text).joined(separator: " ") == words[id], "\(label): \(id)'s passages and words differ")
        var candidates: [[PassageRow]] = []
        for transcript in [now[id], before[id]].compactMap({ $0 }) { candidates.append(await store.passageRows(in: transcript)) }
        guard !candidates.isEmpty else { continue }
        let read = rows.map {
            PassageRow(ordinal: $0.ordinal, startOffset: $0.startOffset, endOffset: $0.endOffset, day: $0.day, date: $0.date,
                       text: $0.text)
        }
        #expect(candidates.contains(read), "\(label): \(id)'s passages are neither its old nor its new transcript")
    }
}

/// Relaunch on `library` and check it fully: committed words, readable days, a rebuild from the JSON,
/// no phantom days, a summary pass that finishes, and the JSON alone holding every word it should.
func expectRecovered(_ operation: StoreOperation, at library: URL, succeeded: Bool, before: [String: Transcript] = [:],
                     _ label: Comment) async throws {
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await expectCommittedWords(operation, in: store, succeeded: succeeded, label)
    try await expectPassagesMatchJSON(library, in: store, requireComplete: false, before: before, label)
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
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, before: before, label)
    #expect(try await store.carriedOverRecordings() == operation.carriedOver(succeeded: succeeded), label)
    if operation == .restoreDamaged {
        // The damaged bytes are kept unchanged wherever the record went.
        let moved = (try? FileManager.default.contentsOfDirectory(at: library.appending(path: "recordings-damaged"),
                                                                    includingPropertiesForKeys: nil)) ?? []
        let inPlace = try? Data(contentsOf: recordFile(library, "alpha"))
        #expect(moved.count <= 1, label)
        #expect(inPlace == damagedBytes || moved.contains { (try? Data(contentsOf: $0)) == damagedBytes }, label)
    }
    let days = Set(try await store.daysNeedingSummary() + store.daysWithSummaries())
    #expect(days.isSubset(of: [faultDay1, faultDay2, faultDay4]), label)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try await store.daysNeedingSummary().isEmpty, label)
    try expectOnlyStoreFiles(in: library, label)

    // Relaunched again, the passage index is current with no rebuild.
    let again = try TranscriptStore(directory: library, timeZone: .gmt)
    try await expectPassagesMatchJSON(library, in: again, requireComplete: true, exact: true, label)
    #expect(await again.rebuildAttempts == 0, label)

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
    let before = decodableTranscripts(library)
    let plan = FaultPlan(target: target, fault: fault, library: library, killedCopy: killed)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await store.setCheckpoint { try plan.check($0) }
    var succeeded = true
    do { try await performOperation(operation, on: store) } catch { succeeded = false }
    let label: Comment = "\(operation.rawValue), \(fault.rawValue) at checkpoint \(target.map { String($0) } ?? "none") (\(plan.firedStep ?? "-"))"
    guard let target else {
        try await expectRecovered(operation, at: library, succeeded: succeeded, before: before, label)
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
            try await expectPassagesMatchJSON(library, in: store, requireComplete: false, before: before, label)
        }
        try expectOnlyStoreFiles(in: library, label)
        plan.free()
        try await expectRecovered(operation, at: library, succeeded: succeeded || wroteJSON, before: before, label)
    case .kill:
        try expectOnlyStoreFiles(in: killed, label)
        try await expectRecovered(operation, at: killed, succeeded: wroteJSON, before: before, label)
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
    for operation in [StoreOperation.saveNew, .saveSummary, .rebuild, .statusWrite, .recoverAfterKill, .recoverUnreadableIndex,
                      .restoreDamaged] {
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
    // The damaged record is moved aside after the stamp is removed and before the new JSON is written.
    let restore = steps[.restoreDamaged] ?? []
    let moved = try #require(restore.firstIndex(of: "save.quarantine"))
    #expect(Array(restore[max(0, moved - 1)...min(restore.count - 1, moved + 1)])
            == ["save.stamp.remove", "save.quarantine", "save.record.write"])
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
    #expect(String(decoding: try Data(contentsOf: library.appending(path: ".transcript-projections")), as: UTF8.self) == "5 GMT")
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
/// failing forever. SQLite reports this truncation as `SQLITE_CORRUPT` (the header names more pages
/// than the file holds).
@Test func aTruncatedIndexIsRebuiltFromTheJSON() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    let size = try #require(try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int)
    let handle = try FileHandle(forWritingTo: database)
    try handle.truncate(atOffset: UInt64(size / 2 + 100))
    try handle.close()
    var failure: SQLiteFailure?
    do {
        let db = try SQLiteDatabase(url: database, create: false)
        for sql in ["SELECT 1 FROM recordings", "SELECT body FROM transcript_fts", "SELECT day FROM transcript_days",
                    "SELECT body FROM summary_fts"] where failure == nil {
            do { try db.execute(sql) } catch let error as SQLiteFailure { failure = error }
        }
    }
    let read = try #require(failure, "the truncated index still read in full")
    #expect(read.code & 0xff == 11, "expected SQLITE_CORRUPT, got \(read.code)")
    #expect(read.meansUnreadableIndex)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("cobalt harbor", in: store))
    #expect(try await store.transcriptDay(faultDay1).summary?.text == "Synthetic amber summary.")
}

/// The failure codes, checked directly: no test here makes SQLite report a short read or an open that
/// fails for space.
@Test func failureCodesAreClassified() {
    // SQLITE_IOERR_SHORT_READ (522) means a truncated file; other I/O errors (10, and 266: IOERR_READ) may pass.
    #expect(SQLiteFailure(detail: "", code: 522).meansUnreadableIndex)
    #expect(!SQLiteFailure(detail: "", code: 10).meansUnreadableIndex)
    #expect(!SQLiteFailure(detail: "", code: 266).meansUnreadableIndex)
    // A full disk: SQLITE_FULL (13), or CANTOPEN (14), IOERR_WRITE (778) or IOERR_FSYNC (1034) over ENOSPC.
    #expect(SQLiteFailure(detail: "", code: 13).meansFull)
    for code: Int32 in [14, 778, 1034] {
        #expect(SQLiteFailure(detail: "", code: code, systemErrno: ENOSPC).meansFull)
        #expect(!SQLiteFailure(detail: "", code: code, systemErrno: EACCES).meansFull)
        #expect(TranscriptStore.isOutOfSpace(SQLiteFailure(detail: "", code: code, systemErrno: ENOSPC)))
    }
    #expect(!SQLiteFailure(detail: "", code: 5, systemErrno: ENOSPC).meansFull)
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

/// Codex review round 1: automatic transcription restores a recording whose JSON is damaged, is not
/// UTF-8, or names another recording; the public read still throws for it, as on `main`. Review round 2:
/// the damaged file is first moved aside unchanged, and nothing reads it there.
@Test(arguments: ["not json", "not utf-8", "names another recording"])
func automaticTranscriptionRestoresADamagedRecord(_ damage: String) async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    switch damage {
    case "not json":
        try Data("{\"recordingID\":".utf8).write(to: alpha)
    case "not utf-8":
        try Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]).write(to: alpha)
    default:
        let text = try String(contentsOf: alpha, encoding: .utf8)
        try Data(text.replacingOccurrences(of: #""alpha""#, with: #""bravo""#).utf8).write(to: alpha)
    }
    let damagedFile = try Data(contentsOf: alpha)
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
    let moved = try FileManager.default.contentsOfDirectory(at: library.appending(path: "recordings-damaged"),
                                                            includingPropertiesForKeys: nil)
    #expect(moved.map(\.lastPathComponent) == [alpha.deletingPathExtension().lastPathComponent + "."
                                                + TranscriptStore.version(of: damagedFile) + ".json"])
    #expect(try moved.map { try Data(contentsOf: $0) } == [damagedFile])
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await store.search("echo valley").map(\.recordingID) == ["alpha"])
    try expectOnlyStoreFiles(in: library, "restored \(damage)")
}

/// Review round 2: JSON that parses but this build can't decode (here, an engine a newer build added)
/// is not damaged. The queue leaves it as it is, with its words, and reports the failure.
@Test func aRecordFromANewerBuildIsNeverReplaced() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    let text = try String(contentsOf: alpha, encoding: .utf8)
    try #require(text.contains(#""speechAnalyzer""#))
    let newer = Data(text.replacingOccurrences(of: #""speechAnalyzer""#, with: #""futureEngine""#).utf8)
    try newer.write(to: alpha)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await #expect(throws: (any Error).self) { try await store.automaticRead(for: "alpha") }
    let recording = TranscriptionRecording(id: "alpha", start: faultDate("2026-12-01T12:00:00Z"), duration: 5, revision: "a1")
    let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
    try await queue.run([recording], deadline: .now + 60) { _ in URL(fileURLWithPath: "/synthetic.wav") }
    #expect(try Data(contentsOf: alpha) == newer)
    #expect(try await store.autoTranscriptionStatus().lastFailure?.hasPrefix("alpha:") == true)
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await store.search("echo valley").isEmpty)
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "recordings-damaged").path))
}

/// Review round 2: if the damaged file can't be moved aside, nothing is saved and it stays in place.
@Test func aDamagedRecordThatCannotBeMovedAsideIsNotReplaced() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let alpha = recordFile(library, "alpha")
    try damagedBytes.write(to: alpha)
    // A file where the folder should be makes the move fail.
    try Data("synthetic".utf8).write(to: library.appending(path: "recordings-damaged"))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let read = try await store.automaticRead(for: "alpha")
    #expect(read.damaged)
    let start = faultDate("2026-12-01T12:00:00Z")
    let recording = TranscriptionRecording(id: "alpha", start: start, duration: 5, revision: "a1")
    await #expect(throws: (any Error).self) {
        try await store.saveAutomatically(faultWords("alpha", "Echo valley synthetic words.", at: start),
                                          recording: recording, replacing: read)
    }
    #expect(try Data(contentsOf: alpha) == damagedBytes)
    #expect(try await store.search("echo valley").isEmpty)
    #expect(try await isFound("amber lantern", in: store))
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

/// The free space a test store reports.
func stubbedSpace(_ store: TranscriptStore, _ bytes: Int64) async -> SpaceBox {
    let space = SpaceBox(bytes)
    await store.setFreeSpace { space.value }
    return space
}

func indexSize(_ library: URL) throws -> Int64 {
    let database = library.appending(path: "transcript-search.sqlite3")
    return try #require(try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int64)
}

/// Review round 2: with less room than the index plus the reserve, an explicit rebuild is refused before
/// it changes anything; the stamp stays. Reads with the stamp missing don't retry the rebuild on every
/// call, and saves still work. Too little room for a rebuild doesn't stop charging for queued work. The
/// rebuild runs once space grows.
@Test func aRebuildThatDoesNotFitChangesNothing() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let stamp = library.appending(path: ".transcript-projections")
    let size = try indexSize(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let space = await stubbedSpace(store, size + TranscriptStore.rebuildReserve / 2)
    do {
        try await store.rebuild()
        Issue.record("the rebuild ran without room")
    } catch let error as CocoaError {
        #expect(error.code == .fileWriteOutOfSpace)
    }
    #expect(FileManager.default.fileExists(atPath: stamp.path))
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3.rebuild").path))
    #expect(await !store.isWaitingForSpace())
    let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
    #expect(try await store.daysNeedingSummary().contains(faultDay2))
    #expect(try await queue.needsCharging())

    try FileManager.default.removeItem(at: stamp)
    for _ in 0..<5 {
        #expect(try await isFound("ghostly orchard", in: store))
        _ = try await store.daysNeedingSummary()
        _ = try await store.transcriptDay(faultDay2)
    }
    #expect(await store.rebuildAttempts == 1)
    try await store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    #expect(try await isFound("dusky meadow", in: store))
    #expect(!FileManager.default.fileExists(atPath: stamp.path))
    #expect(try await queue.needsCharging())

    space.value = 1 << 40
    #expect(try await isFound("ghostly orchard", in: store))
    #expect(await store.rebuildAttempts == 2)
    #expect(FileManager.default.fileExists(atPath: stamp.path))
    #expect(try await store.carriedOverRecordings() == ["ghost"])
}

/// Review round 2: room for one more copy of the index plus the reserve is enough.
@Test func aRebuildFitsWithRoomForOneCopyOfTheIndex() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let size = try indexSize(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, size + size / 2 + TranscriptStore.rebuildReserve)
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["ghost"])
}

/// Review round 2: an unreadable index has nothing to carry over, so its size doesn't count. A large
/// damaged file, with far less room than its size plus the reserve, is still rebuilt from the JSON.
@Test func aLargeUnreadableIndexIsRebuiltWhateverItsSize() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let damaged: Int64 = 16 << 20
    try Data(repeating: 0x5A, count: Int(damaged)).write(to: library.appending(path: "transcript-search.sqlite3"))
    try FileManager.default.removeItem(at: library.appending(path: ".transcript-projections"))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, damaged / 2)
    #expect(damaged / 2 < damaged + TranscriptStore.rebuildReserve)
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await isFound("cobalt harbor", in: store))
    #expect(try indexSize(library) < damaged)
}

/// Review round 3, the control for the case above: a readable index of the same size, with the same
/// room, is refused.
@Test func aLargeReadableIndexWithTheSameRoomIsRefused() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let large: Int64 = 16 << 20
    do {
        let db = try SQLiteDatabase(url: library.appending(path: "transcript-search.sqlite3"), create: false)
        try db.execute("CREATE TABLE synthetic_padding (x BLOB)")
        try db.execute("INSERT INTO synthetic_padding VALUES (zeroblob(\(large)))")
    }
    #expect(try indexSize(library) >= large)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, large / 2)
    do {
        try await store.rebuild()
        Issue.record("the rebuild ran without room")
    } catch let error as CocoaError {
        #expect(error.code == .fileWriteOutOfSpace)
    }
    #expect(try await isFound("ghostly orchard", in: store))
}

/// Review round 3: the space wait is measured in bytes actually free. Space the system can purge doesn't
/// hide a full disk, and the wait ends once a purge really frees space.
@Test func theSpaceWaitCountsOnlyRealFreeSpace() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, 64 << 20)
    let real = SpaceBox(0)
    await store.setRealFreeSpace { real.value }
    await store.setCheckpoint { step in if step == "save.record.write" { throw POSIXError(.ENOSPC) } }
    let delta = faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z"))
    await #expect(throws: POSIXError.self) { try await store.save(delta) }
    #expect(await store.isWaitingForSpace())
    real.value = 1 << 20
    #expect(await !store.isWaitingForSpace())
}

/// Review round 3: on a full disk SQLite's failure to create a file usually reports ENOENT, so a
/// `SQLITE_CANTOPEN` counts as a full disk when less than 1 MiB is actually free, and not otherwise.
@Test(arguments: [Int64(512 << 10), 64 << 20])
func aFileThatCannotBeCreatedOnAFullDiskWaitsForSpace(_ free: Int64) async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, free)
    await store.setChecksRoomBeforeRebuild(false)
    await store.setCheckpoint { step in
        if step == "rebuild.staging.write" { throw SQLiteFailure(detail: "unable to open database file", code: 14, systemErrno: ENOENT) }
    }
    await #expect(throws: SQLiteFailure.self) { try await store.rebuild() }
    #expect(await store.isWaitingForSpace() == (free < TranscriptStore.retryGrowth))
    #expect(try await isFound("amber lantern", in: store))
}

/// Review round 2: a write that really hits a full disk stops charging wakes until free space grows by
/// 1 MiB, not until a timer runs out; a save that succeeds also ends the wait.
@Test func aWriteThatHitsAFullDiskWaitsForSpace() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let space = await stubbedSpace(store, 64 << 20)
    let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
    #expect(try await queue.needsCharging())
    await store.setCheckpoint { step in if step == "save.record.write" { throw POSIXError(.ENOSPC) } }
    let delta = faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z"))
    await #expect(throws: POSIXError.self) { try await store.save(delta) }
    #expect(await store.isWaitingForSpace())
    #expect(try await !queue.needsCharging())
    // Smaller growth doesn't end it. (A rebuild that succeeds would: there was room after all.)
    space.value += 512 << 10
    #expect(await store.isWaitingForSpace())
    space.value += 512 << 10
    #expect(await !store.isWaitingForSpace())
    #expect(try await queue.needsCharging())

    // The queue's status write fails the same way; a save that succeeds ends the wait.
    await store.setCheckpoint { step in if step == "status.write" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) { try await store.saveStatus(AutoTranscriptionStatus()) }
    #expect(await store.isWaitingForSpace())
    await store.setCheckpoint { _ in }
    try await store.save(delta)
    #expect(await !store.isWaitingForSpace())
}

/// A rebuild that fails partway removes its partial index, so the space it took is free again, and a
/// real full disk there stops charging wakes until space grows.
@Test func aFailedRebuildRemovesItsPartialIndex() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    _ = await stubbedSpace(store, 1 << 40)
    await store.setCheckpoint { step in if step == "rebuild.staging.commit" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) { try await store.rebuild() }
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3.rebuild").path))
    #expect(await store.isWaitingForSpace())
    #expect(try await isFound("amber lantern", in: store))
}

/// Overwrite one page of a database with bytes that are no page at all.
func damagePage(_ page: Int, of database: URL) throws {
    var bytes = [UInt8](try Data(contentsOf: database))
    let raw = Int(bytes[16]) << 8 | Int(bytes[17])
    let pageSize = raw == 1 ? 65_536 : raw
    for offset in (page - 1) * pageSize..<page * pageSize { bytes[offset] = 0xFF }
    try Data(bytes).write(to: database)
}

/// Review round 2: damage confined to the recordings table's UNIQUE index (which an ordinary save's
/// lookup can hit, leaving the stamp missing) hides no recording: the rebuild lists them by scanning the
/// table and reads their words by row, so the words that exist only in the index are kept.
@Test func damageToTheRecordingsIndexKeepsEveryWord() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedLibrary(library)
    let database = library.appending(path: "transcript-search.sqlite3")
    var root = 0
    do {
        let db = try SQLiteDatabase(url: database, create: false)
        try db.query("SELECT rootpage FROM sqlite_master WHERE name = 'sqlite_autoindex_recordings_1'") {
            root = Int(SQLiteDatabase.int64($0, 0))
        }
    }
    try #require(root > 1)
    try damagePage(root, of: database)
    do {
        let db = try SQLiteDatabase(url: database, create: false)
        #expect(throws: SQLiteFailure.self) { try db.execute("SELECT 1 FROM recordings WHERE id = 'ghost'") }
    }
    try FileManager.default.removeItem(at: library.appending(path: ".transcript-projections"))
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await store.search("amber lantern").map(\.recordingID) == ["alpha"])
    #expect(try await store.search("cobalt harbor").map(\.recordingID) == ["bravo"])
}
