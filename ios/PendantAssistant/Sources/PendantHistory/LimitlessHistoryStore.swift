#if canImport(SQLite3)
import Foundation
import PendantModels
import SQLite3

/// Why the history could not be read or written.
public enum HistoryStoreError: Error, Sendable, Equatable, LocalizedError {
    /// The disk is full: nothing more was written, and everything stored before is kept.
    case full
    /// The history can't be opened or written now (the iPhone is locked, an I/O error). It is kept.
    case unavailable(String)
    /// The folder chosen is inside the history's own folder.
    case folderInsideHistory

    public var errorDescription: String? {
        switch self {
        case .full: "This iPhone is out of space, so the import stopped. Everything imported before is kept."
        case .unavailable(let reason): reason
        case .folderInsideHistory: "That folder is part of Keeper's own copy of the history."
        }
    }
}

/// How an import ended.
public enum HistoryImportState: String, Sendable, Codable, Equatable {
    /// Still running, or the app stopped during it (shown as `interrupted` after the next open).
    case running
    /// Every day was read and saved, with nothing left out.
    case complete
    /// Every day was read, and some material was left out (listed in `problems`).
    case partial
    /// The store could not save a day (a full disk, a locked iPhone). Days saved before are kept.
    case stopped
    /// The app stopped during the import. Days saved before are kept.
    case interrupted
    case cancelled
}

/// Why an import stopped before its last day.
public enum HistoryStopReason: String, Sendable, Codable, Equatable {
    case full, unavailable
}

/// What an import did. Holds counts and problem kinds only: no text, title or speaker name.
public struct HistoryImportReport: Sendable, Equatable, Codable {
    public var id: String
    public var started: Date
    public var finished: Date?
    public var state: HistoryImportState
    public var stopReason: HistoryStopReason?
    public var daysRead = 0
    public var daysSaved = 0
    public var entriesAdded = 0
    public var entriesChanged = 0
    public var entriesUnchanged = 0
    public var entriesRemoved = 0
    public var clipsAdded = 0
    public var clipsUnchanged = 0
    public var emptyWindows = 0
    public var problems: [HistoryProblem] = []

    public init(id: String, started: Date, state: HistoryImportState) {
        self.id = id
        self.started = started
        self.state = state
    }

    /// Problems that only say what the export is, and leave nothing out.
    static let informational: Set<HistoryProblem.Kind> = [.ignoredName, .dayIncomplete, .dayAlreadyComplete, .audioUnrecorded]

    /// Adds problems, merging repeats of one kind on one day into a count.
    mutating func note(_ found: [HistoryProblem]) {
        for problem in found {
            if let index = problems.firstIndex(where: { $0.kind == problem.kind && $0.day == problem.day }) {
                problems[index].count += problem.count
            } else {
                problems.append(problem)
            }
        }
    }
}

/// Imported Limitless history (parity plan phase 6a, docs/keeper-ai-design.md §20): the lifelog text and
/// verified Ogg audio of `api_export.py` folders, kept on this iPhone in its own folder,
/// `Application Support/Pendant Keeper/Limitless History`:
///
/// - `history.sqlite3`: entries (one per lifelog), their segments with a full-text index, the days read,
///   the audio windows and a record of each import. `PRAGMA user_version` 1.
/// - `audio/<sha256>.ogg`: verified audio (`HistoryAudioVault`).
///
/// It is separate from everything Keeper records: it never reads or writes the recording archive, its
/// ledger, the transcript library or `Assistant Library`, and none of its IDs is a recording ID. Every
/// entry's ID is in the imported-history namespace (`ImportedHistorySource`), which every outbound check
/// refuses, so nothing here can be sent to a provider, handed off or exported.
///
/// - **Protected.** On iOS the folder, the database (and its journal) and every audio file use
///   `completeUnlessOpen`. The folder is excluded from the iCloud device backup unless `includeInBackup`
///   (owner decision pending; the history can be imported again from the export folder).
/// - **Re-importable.** Importing the same folder again adds and changes nothing. An entry's ID comes from
///   its lifelog's ID, so a lifelog in two exports, or in two day folders of one export, is kept once.
/// - **Never downgraded.** A day read from a folder without `_complete.json` never replaces a day already
///   imported complete, and an incomplete copy of a lifelog never replaces a complete one.
/// - **One day at a time.** Each day is saved in one SQLite transaction, after its audio is copied and
///   verified. A failure in a day rolls that day back; days saved before are kept, so importing again
///   finishes the job without duplicates. An import the app stopped during is shown as interrupted.
/// - **Never deleted.** A damaged file, or one from a newer version, is set aside beside it and a new one
///   started.
/// - **Read-only source.** The export folder is only ever read (`LimitlessExportFolder`).
public actor LimitlessHistoryStore {
    public static let folderName = "Limitless History"
    public static let fileName = "history.sqlite3"
    public static let audioFolderName = "audio"
    public static let schemaVersion = 1

    public nonisolated let directory: URL
    public nonisolated let includeInBackup: Bool
    private let support: URL
    private let limits: HistoryLimits
    private let now: @Sendable () -> Date
    private var database: HistoryDatabase?
    private var vault: HistoryAudioVault?
    /// Files set aside since this store opened.
    public private(set) var setAside: [String] = []

    /// Called before each step that changes the database, with the step's name. Tests inject a full disk
    /// or a stop here. It does nothing in the app.
    private var checkpoint: @Sendable (String) throws -> Void = { _ in }

    /// `support` is the app's support folder, the parent of `Limitless History`.
    public init(support: URL, includeInBackup: Bool = false, limits: HistoryLimits = .standard,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.support = support
        self.includeInBackup = includeInBackup
        self.limits = limits
        self.now = now
        directory = support.appending(path: Self.folderName, directoryHint: .isDirectory)
    }

    func setCheckpoint(_ checkpoint: @escaping @Sendable (String) throws -> Void) { self.checkpoint = checkpoint }
    /// Tests only: closes the connection, as a relaunch would.
    func close() {
        database = nil
        vault = nil
    }
    /// Tests only: runs SQL on the open file.
    func executeForTests(_ sql: String) throws { try requireOpen().execute(sql) }

    public func open() throws { _ = try requireOpen() }

    // MARK: Importing

    /// Imports an export folder (`LimitlessExportFolder`). Throws `HistoryFolderError` when the folder
    /// can't be read at all, and `HistoryStoreError` when the store can't be opened. Otherwise returns what
    /// happened, including an import that stopped partway (`HistoryImportState.stopped`).
    public func importFolder(at url: URL) throws -> HistoryImportReport {
        let folder = try LimitlessExportFolder(root: url, limits: limits)
        return try importFolder(folder)
    }

    public func importFolder(_ folder: LimitlessExportFolder) throws -> HistoryImportReport {
        let db = try requireOpen()
        guard let vault else { throw HistoryStoreError.unavailable("The history's audio folder could not be opened.") }
        let own = vault.directory.deletingLastPathComponent().path
        // The export's parent is resolved. Use the history folder's on-disk spelling too,
        // and compare identities for the selected directory itself (opened without following links).
        var selected = stat(), history = stat()
        guard lstat(folder.root.path, &selected) == 0 else { throw HistoryFolderError.unreadable }
        guard lstat(own, &history) == 0, let resolved = realpath(own, nil) else {
            throw HistoryStoreError.unavailable("Keeper's history folder could not be opened.")
        }
        let historyPath = String(cString: resolved)
        free(resolved)
        let sameFolder = selected.st_dev == history.st_dev && selected.st_ino == history.st_ino
        if sameFolder || folder.root.path.hasPrefix(historyPath + "/") {
            throw HistoryStoreError.folderInsideHistory
        }
        let listing = try folder.dayNames()
        var report = HistoryImportReport(id: UUID().uuidString, started: now(), state: .running)
        report.note(listing.problems)
        try transaction(db, step: "history.import.begin") {
            try db.execute("INSERT INTO imports (id, started, state, report) VALUES (?, ?, ?, ?)",
                           [.text(report.id), .real(report.started.timeIntervalSince1970), .text(report.state.rawValue),
                            .text(try Self.json(report))])
        }
        var stop: HistoryStopReason?
        var cancelled = false
        for day in listing.days {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let batch = folder.readDay(day)
            report.daysRead += 1
            report.note(batch.problems)
            report.emptyWindows += batch.emptyWindows
            var clips: [(window: HistoryAudioWindow, digest: String, bytes: Int64)] = []
            for window in batch.windows {
                do {
                    // Prefer the stored bytes even when a newer recheck disagrees. The original
                    // candidate can repair a damaged local copy without copying the conflicting file.
                    var wanted = window
                    try db.query("SELECT digest, bytes FROM clips WHERE window_start = ? AND window_end = ?",
                                 [.integer(window.startMilliseconds), .integer(window.endMilliseconds)]) { row in
                        let digest = row.text(0), bytes = row.integer(1)
                        wanted.candidates.removeAll { $0.digest != digest || $0.bytes != bytes }
                    }
                    // A missing or damaged recheck lost to the fallback on the first import.
                    // Only a usable newer copy (or no matching record at all) conflicts on replay.
                    let newer = window.candidates.prefix { $0 != wanted.candidates.first }
                    if wanted.candidates.isEmpty || newer.contains(where: { vault.verify($0, day: day, from: folder) }) {
                        report.note([HistoryProblem(.audioConflict, day: day)])
                    }
                    guard !wanted.candidates.isEmpty else { continue }
                    switch try vault.store(wanted, day: day, from: folder) {
                    case .stored(let digest, let bytes), .present(let digest, let bytes):
                        clips.append((window, digest, bytes))
                    }
                } catch let failure as HistoryAudioVault.Failure {
                    report.note([HistoryProblem(failure.kind, day: day)])
                    if failure.full { stop = .full }
                    else if failure.kind == .audioNotSaved { stop = .unavailable }
                } catch {
                    stop = (mapped(error) as? HistoryStoreError) == .full ? .full : .unavailable
                }
                if stop != nil { break }
            }
            if stop != nil {
                report.note([HistoryProblem(.dayNotSaved, day: day)])
                break
            }
            if clips.isEmpty && (batch.state == .rejected || batch.state == .absent) { continue }
            do {
                let counts = try saveDay(batch, clips: clips, importID: report.id, db: db)
                report.daysSaved += 1
                report.entriesAdded += counts.added
                report.entriesChanged += counts.changed
                report.entriesUnchanged += counts.unchanged
                report.entriesRemoved += counts.removed
                report.clipsAdded += counts.clipsAdded
                report.clipsUnchanged += counts.clipsUnchanged
                report.note(counts.problems)
            } catch {
                report.note([HistoryProblem(.dayNotSaved, day: day)])
                stop = (error as? HistoryStoreError) == .full ? .full : .unavailable
                break
            }
        }
        report.finished = now()
        report.stopReason = stop
        if stop != nil {
            report.state = .stopped
        } else if cancelled {
            report.state = .cancelled
        } else {
            let losesMaterial = report.problems.contains { !HistoryImportReport.informational.contains($0.kind) }
            report.state = losesMaterial ? .partial : .complete
        }
        // If this can't be saved, the record stays `running` and reads as interrupted after the next open.
        try? transaction(db, step: "history.import.finish") {
            try db.execute("UPDATE imports SET finished = ?, state = ?, report = ? WHERE id = ?",
                           [.optional(report.finished), .text(report.state.rawValue), .text(try Self.json(report)), .text(report.id)])
        }
        if let referenced = try? referencedDigests(db) { vault.prune(keeping: referenced) }
        return report
    }

    private struct DayCounts {
        var added = 0, changed = 0, unchanged = 0, removed = 0, clipsAdded = 0, clipsUnchanged = 0
        var problems: [HistoryProblem] = []
    }

    /// Saves one day in one transaction: its entries, the day's state and its verified audio windows.
    private func saveDay(_ batch: HistoryDayBatch, clips: [(window: HistoryAudioWindow, digest: String, bytes: Int64)],
                         importID: String, db: HistoryDatabase) throws -> DayCounts {
        var counts = DayCounts()
        try transaction(db, step: "history.day.commit") {
            counts = DayCounts()
            switch batch.state {
            case .complete, .incomplete, .truncated:
                try saveEntries(batch, importID: importID, db: db, counts: &counts)
            case .rejected, .absent:
                break
            }
            for clip in clips {
                var existing: String?
                try db.query("SELECT digest FROM clips WHERE window_start = ? AND window_end = ?",
                             [.integer(clip.window.startMilliseconds), .integer(clip.window.endMilliseconds)]) { existing = $0.text(0) }
                if existing == nil {
                    try db.execute("""
                        INSERT INTO clips (window_start, window_end, digest, bytes, source_day, import_id) VALUES (?, ?, ?, ?, ?, ?)
                        """, [.integer(clip.window.startMilliseconds), .integer(clip.window.endMilliseconds), .text(clip.digest),
                              .integer(clip.bytes), .text(batch.day), .text(importID)])
                    counts.clipsAdded += 1
                } else if existing == clip.digest {
                    counts.clipsUnchanged += 1
                } else {
                    // A saved window is never replaced, as the exporter never overwrites a saved file.
                    counts.problems.append(HistoryProblem(.audioConflict, day: batch.day))
                }
            }
        }
        return counts
    }

    private func saveEntries(_ batch: HistoryDayBatch, importID: String, db: HistoryDatabase,
                             counts: inout DayCounts) throws {
        // A folder name alone does not say which instants were exported. A provisional export
        // has no zone, so judge its rows by start time against each completed interval.
        func interval(_ name: String?) -> DateInterval? {
            guard let name, let zone = TimeZone(identifier: name) else { return nil }
            return HistoryTime.interval(ofDay: batch.day, in: zone)
        }
        var covered: [DateInterval] = []
        if batch.state != .complete {
            try db.query("SELECT time_zone FROM days WHERE day = ? AND state = 'complete'", [.text(batch.day)]) {
                if let day = interval($0.optionalText(0)) { covered.append(day) }
            }
        }
        var skipped = false
        for entry in batch.entries {
            if covered.contains(where: { $0.start <= entry.start && entry.start < $0.end }) {
                skipped = true
                continue
            }
            switch try upsert(entry, importID: importID, db: db) {
            case .added: counts.added += 1
            case .changed: counts.changed += 1
            case .unchanged: counts.unchanged += 1
            }
        }
        if skipped { counts.problems.append(HistoryProblem(.dayAlreadyComplete, day: batch.day)) }

        // Only a fully readable manifest can establish that an earlier entry disappeared.
        guard batch.state == .complete, !batch.problems.contains(where: { $0.kind == .lifelogUnusable }),
              let day = interval(batch.timeZone), let zone = batch.timeZone else { return }
        let listed = Set(batch.entries.map(\.id))
        var provisional: [String] = []
        try db.query("SELECT id FROM entries WHERE source_day = ? AND complete = 0 AND start >= ? AND start < ?",
                     [.text(batch.day), .real(day.start.timeIntervalSince1970), .real(day.end.timeIntervalSince1970)]) {
            provisional.append($0.text(0))
        }
        for id in provisional where !listed.contains(id) {
            try deleteEntry(id, db: db)
            counts.removed += 1
        }
        try db.execute("""
            INSERT OR REPLACE INTO days (day, state, time_zone, import_id, entries)
            VALUES (?, 'complete', ?, ?, ?)
            """, [.text(batch.day), .text(zone), .text(importID), .integer(Int64(batch.entries.count))])
    }

    private enum UpsertOutcome { case added, changed, unchanged }

    private func upsert(_ entry: HistoryEntry, importID: String, db: HistoryDatabase) throws -> UpsertOutcome {
        var found = false
        var storedComplete = false
        var storedUpdated: Date?
        var storedHash = ""
        var storedDay = ""
        try db.query("SELECT complete, updated, content_hash, source_day FROM entries WHERE id = ?", [.text(entry.id)]) { row in
            found = true
            storedComplete = row.integer(0) != 0
            storedUpdated = row.optionalDate(1)
            storedHash = row.text(2)
            storedDay = row.text(3)
        }
        let hash = entry.contentHash
        guard found else {
            try insert(entry, hash: hash, importID: importID, db: db)
            return .added
        }
        guard entry.supersedes(complete: storedComplete, updated: storedUpdated, sourceDay: storedDay) else {
            return .unchanged
        }
        if hash == storedHash {
            if entry.complete != storedComplete || entry.updated != storedUpdated || entry.sourceDay != storedDay {
                try db.execute("""
                    UPDATE entries SET complete = ?, updated = ?, source_day = ?, time_zone = ?, import_id = ? WHERE id = ?
                    """, [.integer(entry.complete ? 1 : 0), .optional(entry.updated), .text(entry.sourceDay),
                          .optional(entry.timeZone), .text(importID), .text(entry.id)])
            }
            return .unchanged
        }
        try deleteEntry(entry.id, db: db)
        try insert(entry, hash: hash, importID: importID, db: db)
        return .changed
    }

    private func insert(_ entry: HistoryEntry, hash: String, importID: String, db: HistoryDatabase) throws {
        try db.execute("""
            INSERT INTO entries (id, title, start, end, source_day, time_zone, complete, updated, content_hash, import_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(entry.id), .text(entry.title), .real(entry.start.timeIntervalSince1970), .real(entry.end.timeIntervalSince1970),
                  .text(entry.sourceDay), .optional(entry.timeZone), .integer(entry.complete ? 1 : 0), .optional(entry.updated),
                  .text(hash), .text(importID)])
        for segment in entry.segments {
            try db.execute("""
                INSERT INTO segments (entry_id, ordinal, kind, depth, speaker, start, end, text, hash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(entry.id), .integer(Int64(segment.ordinal)), .text(segment.kind.rawValue), .integer(Int64(segment.depth)),
                      .optional(segment.speaker), .optional(segment.start), .optional(segment.end), .text(segment.text),
                      .text(HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: segment.ordinal, text: segment.text))])
            try db.execute("INSERT INTO segment_fts (rowid, text) VALUES (?, ?)", [.integer(db.lastInsertedRow), .text(segment.text)])
        }
    }

    private func deleteEntry(_ id: String, db: HistoryDatabase) throws {
        try db.execute("DELETE FROM segment_fts WHERE rowid IN (SELECT id FROM segments WHERE entry_id = ?)", [.text(id)])
        try db.execute("DELETE FROM segments WHERE entry_id = ?", [.text(id)])
        try db.execute("DELETE FROM entries WHERE id = ?", [.text(id)])
    }

    private func referencedDigests(_ db: HistoryDatabase) throws -> Set<String> {
        var digests = Set<String>()
        try read(db) { try db.query("SELECT DISTINCT digest FROM clips") { digests.insert($0.text(0)) } }
        return digests
    }

    // MARK: Reading

    /// The entries that start on `day` (`yyyy-MM-dd`) in `timeZone`, by start time. Each lifelog is listed
    /// once, on the day it starts, however many export days or imports it came from.
    public func entries(onDay day: String, timeZone: TimeZone) throws -> [HistoryEntrySummary] {
        guard let interval = HistoryTime.interval(ofDay: day, in: timeZone) else { return [] }
        return try entries(startingIn: interval)
    }

    /// The entries that start in `interval`, by start time.
    public func entries(startingIn interval: DateInterval) throws -> [HistoryEntrySummary] {
        let db = try requireOpen()
        var found: [HistoryEntrySummary] = []
        try read(db) {
            try db.query("""
                SELECT id, title, start, end, complete, source_day FROM entries WHERE start >= ? AND start < ? ORDER BY start, id
                """, [.real(interval.start.timeIntervalSince1970), .real(interval.end.timeIntervalSince1970)]) { row in
                found.append(HistoryEntrySummary(id: row.text(0), title: row.text(1), start: Date(timeIntervalSince1970: row.real(2)),
                                                 end: Date(timeIntervalSince1970: row.real(3)), complete: row.integer(4) != 0,
                                                 sourceDay: row.text(5)))
            }
        }
        return found
    }

    /// One entry with its segments. Nil for an ID that is not a stored entry, a recording ID included.
    public func entry(id: String) throws -> HistoryEntry? {
        guard ImportedHistorySource.isWellFormed(id) else { return nil }
        let db = try requireOpen()
        var entry: HistoryEntry?
        try read(db) {
            try db.query("""
                SELECT id, title, start, end, source_day, time_zone, complete, updated FROM entries WHERE id = ?
                """, [.text(id)]) { row in
                entry = HistoryEntry(id: row.text(0), title: row.text(1), start: Date(timeIntervalSince1970: row.real(2)),
                                     end: Date(timeIntervalSince1970: row.real(3)), sourceDay: row.text(4), timeZone: row.optionalText(5),
                                     complete: row.integer(6) != 0, updated: row.optionalDate(7), segments: [])
            }
            guard entry != nil else { return }
            try db.query("""
                SELECT ordinal, kind, depth, text, speaker, start, end FROM segments WHERE entry_id = ? ORDER BY ordinal
                """, [.text(id)]) { row in
                entry?.segments.append(Self.segment(row, from: 0))
            }
        }
        return entry
    }

    /// Segments holding `phrase` (its words in order, ignoring case and diacritics), best match first, at
    /// most `limit` (1 to 500). The phrase is always quoted, so no word in it is read as search syntax.
    ///
    /// With `interval` (phase 6a-4, on-device Ask's date scope), only segments that start in it are found: a segment's
    /// own start, or its entry's start when the segment has none. The same index is read; nothing is copied.
    /// Ask can also confine name matches to the entries of its dated hits (at most 450 from nine 50-hit queries).
    public func search(phrase: String, limit: Int = 50, startingIn interval: DateInterval? = nil,
                       entryIDs: Set<String>? = nil) throws -> [HistorySearchHit] {
        if let entryIDs {
            guard !entryIDs.isEmpty else { return [] }
            guard entryIDs.count <= 500 else { throw HistoryStoreError.unavailable("Too many history entries to search.") }
        }
        let words = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.utf8.count <= 1_000, !words.utf8.contains(0) else { return [] }
        let expression = "\"" + words.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let db = try requireOpen()
        var hits: [HistorySearchHit] = []
        var bindings: [HistoryValue] = [.text(expression)]
        var scope = ""
        if let interval {
            scope = " AND COALESCE(s.start, e.start) >= ? AND COALESCE(s.start, e.start) < ?"
            bindings += [.real(interval.start.timeIntervalSince1970), .real(interval.end.timeIntervalSince1970)]
        }
        if let entryIDs {
            let placeholders = Array(repeating: "?", count: entryIDs.count).joined(separator: ",")
            scope += " AND s.entry_id IN (\(placeholders))"
            bindings += entryIDs.map(HistoryValue.text)
        }
        bindings.append(.integer(Int64(min(max(limit, 1), 500))))
        try read(db) {
            try db.query("""
                SELECT s.ordinal, s.kind, s.depth, s.text, s.speaker, s.start, s.end, s.entry_id, s.hash, e.title, e.start, e.end
                FROM segment_fts JOIN segments s ON s.id = segment_fts.rowid JOIN entries e ON e.id = s.entry_id
                WHERE segment_fts MATCH ?\(scope) ORDER BY segment_fts.rank, e.start DESC, s.ordinal LIMIT ?
                """, bindings) { row in
                hits.append(HistorySearchHit(entryID: row.text(7), entryTitle: row.text(9),
                                             entryStart: Date(timeIntervalSince1970: row.real(10)),
                                             segment: Self.segment(row, from: 0), segmentHash: row.text(8),
                                             entryEnd: Date(timeIntervalSince1970: row.real(11))))
            }
        }
        return hits
    }

    /// Verified audio whose window overlaps `interval`, by window start, one clip per window. Only files still present
    /// with their recorded size are returned. Play one only through `playbackAudio(for:)`, which checks it in full.
    public func clips(overlapping interval: DateInterval) throws -> [HistoryAudioClip] {
        let db = try requireOpen()
        guard let vault else { return [] }
        var rows: [(Int64, Int64, String, Int64)] = []
        try read(db) {
            try db.query("""
                SELECT window_start, window_end, digest, bytes FROM clips WHERE window_start < ? AND window_end > ?
                ORDER BY window_start, window_end
                """, [.integer(Int64((interval.end.timeIntervalSince1970 * 1000).rounded(.up))),
                      .integer(Int64((interval.start.timeIntervalSince1970 * 1000).rounded(.down)))]) { row in
                rows.append((row.integer(0), row.integer(1), row.text(2), row.integer(3)))
            }
        }
        return rows.compactMap { start, end, digest, bytes in
            vault.fileURL(digest: digest, bytes: bytes).map {
                HistoryAudioClip(start: Date(timeIntervalSince1970: Double(start) / 1000), end: Date(timeIntervalSince1970: Double(end) / 1000),
                                 digest: digest, bytes: bytes, fileURL: $0)
            }
        }
    }

    /// Whether a clip's file still has its size and SHA-256, read again in full (before playback, say).
    public func verify(_ clip: HistoryAudioClip) throws -> Bool {
        _ = try requireOpen()
        guard let vault, vault.fileURL(digest: clip.digest, bytes: clip.bytes) == clip.fileURL else { return false }
        return vault.verify(digest: clip.digest, bytes: clip.bytes)
    }

    /// Opens a window's audio for playback on this iPhone (phase 6a-3). The window must still be stored with the audio
    /// the link names (`HistoryPlaybackRefusal.gone` or `.changed` otherwise), and the file is opened by descriptor in
    /// the history's own audio folder, without following a link, then checked in full through that descriptor: one
    /// link, the recorded size and SHA-256, and an Ogg page first (`.damaged` otherwise). The result reads only that
    /// open file and carries no path. Throws `HistoryStoreError` when the store can't be opened.
    public func playbackAudio(for link: HistoryAudioLink) throws -> HistoryPlaybackAudio {
        let db = try requireOpen()
        guard let vault else { throw HistoryPlaybackRefusal.damaged }
        var stored: (digest: String, bytes: Int64)?
        try read(db) {
            try db.query("SELECT digest, bytes FROM clips WHERE window_start = ? AND window_end = ?",
                         [.integer(link.startMilliseconds), .integer(link.endMilliseconds)]) { row in
                stored = (row.text(0), row.integer(1))
            }
        }
        guard let stored else { throw HistoryPlaybackRefusal.gone }
        guard stored.digest == link.digest, stored.bytes == link.bytes else { throw HistoryPlaybackRefusal.changed }
        guard let descriptor = vault.openVerified(digest: link.digest, bytes: link.bytes) else {
            throw HistoryPlaybackRefusal.damaged
        }
        return HistoryPlaybackAudio(start: link.start, end: link.end, byteCount: link.bytes, descriptor: descriptor)
    }

    /// Today and History share this unfiltered list, including days with audio alone.
    public func historyDayNames(timeZone: TimeZone) throws -> [String] {
        let entries = try dayNames(timeZone: timeZone)
        let audio = try audioDayNames(timeZone: timeZone)
        return HistoryDays.newestFirst(entries + audio)
    }

    /// The local days, in `timeZone`, that stored audio windows cover, oldest first, each once. A window that crosses
    /// midnight is on both days. A window ending exactly at midnight is not on the next day.
    public func audioDayNames(timeZone: TimeZone) throws -> [String] {
        let db = try requireOpen()
        guard let vault else { return [] }
        var windows: [(Int64, Int64)] = []
        try read(db) {
            try db.query("SELECT window_start, window_end, digest, bytes FROM clips ORDER BY window_start") { row in
                guard vault.fileURL(digest: row.text(2), bytes: row.integer(3)) != nil else { return }
                windows.append((row.integer(0), row.integer(1)))
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var names = Set<String>()
        for (start, end) in windows where end > start {
            let first = Date(timeIntervalSince1970: Double(start) / 1000)
            let last = Date(timeIntervalSince1970: Double(end - 1) / 1000)
            guard var day = calendar.dateInterval(of: .day, for: first) else { continue }
            // Windows are at most two hours (`HistoryLimits.maximumWindowMilliseconds`); the cap only bounds the loop.
            for _ in 0..<3 {
                let parts = calendar.dateComponents([.year, .month, .day], from: day.start)
                if let year = parts.year, let month = parts.month, let date = parts.day {
                    names.insert(String(format: "%04d-%02d-%02d", year, month, date))
                }
                guard day.end <= last, let next = calendar.dateInterval(of: .day, for: day.end) else { break }
                day = next
            }
        }
        return names.sorted()
    }

    /// Every import, newest first.
    public func imports() throws -> [HistoryImportReport] {
        let db = try requireOpen()
        var reports: [HistoryImportReport] = []
        try read(db) {
            try db.query("SELECT report, state FROM imports ORDER BY started DESC, id") { row in
                guard var report = try? JSONDecoder().decode(HistoryImportReport.self, from: Data(row.text(0).utf8)) else { return }
                report.state = HistoryImportState(rawValue: row.text(1)) ?? report.state
                reports.append(report)
            }
        }
        return reports
    }

    /// The days in `timeZone` that have at least one entry, oldest first.
    public func dayNames(timeZone: TimeZone) throws -> [String] {
        let db = try requireOpen()
        var starts: [Double] = []
        try read(db) { try db.query("SELECT start FROM entries ORDER BY start") { starts.append($0.real(0)) } }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var names: [String] = []
        for start in starts {
            let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: start))
            guard let year = parts.year, let month = parts.month, let day = parts.day else { continue }
            let name = String(format: "%04d-%02d-%02d", year, month, day)
            if names.last != name { names.append(name) }
        }
        return names
    }

    /// How many entries, segments and audio windows are stored.
    public func counts() throws -> (entries: Int, segments: Int, clips: Int) {
        let db = try requireOpen()
        var result = (entries: 0, segments: 0, clips: 0)
        try read(db) {
            try db.query("SELECT (SELECT count(*) FROM entries), (SELECT count(*) FROM segments), (SELECT count(*) FROM clips)") { row in
                result = (Int(row.integer(0)), Int(row.integer(1)), Int(row.integer(2)))
            }
        }
        return result
    }

    private static func segment(_ row: HistoryRow, from column: Int32) -> HistorySegment {
        HistorySegment(ordinal: Int(row.integer(column)), kind: HistorySegmentKind(rawValue: row.text(column + 1)) ?? .other,
                       depth: Int(row.integer(column + 2)), text: row.text(column + 3), speaker: row.optionalText(column + 4),
                       start: row.optionalDate(column + 5), end: row.optionalDate(column + 6))
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: Opening

    private func requireOpen() throws -> HistoryDatabase {
        if let database { return database }
        do {
            return try openStore()
        } catch {
            database = nil
            vault = nil
            throw mapped(error)
        }
    }

    private func openStore() throws -> HistoryDatabase {
        let folder = try prepareDirectory()
        let audio = try prepareFolder(folder.appending(path: Self.audioFolderName, directoryHint: .isDirectory))
        let file = folder.appending(path: Self.fileName)
        try checkFile(file)
        if !FileManager.default.fileExists(atPath: file.path) { try checkpoint("history.create") }
        var opened: HistoryDatabase? = try HistoryDatabase(url: file, create: true)
        switch try state(of: opened!) {
        case .current:
            break
        case .empty:
            try migrate(opened!)
        case .unusable:
            opened = nil
            try setFileAside(file, audio: audio, in: folder)
            _ = try prepareFolder(audio)
            try checkpoint("history.create")
            opened = try HistoryDatabase(url: file, create: true)
            guard try state(of: opened!) == .empty else {
                throw HistoryStoreError.unavailable("The Limitless history could not be started again.")
            }
            try migrate(opened!)
        }
        let db = opened!
        try db.execute("PRAGMA secure_delete = ON")
        // An import the app stopped during.
        try transaction(db, step: "history.recover") {
            try db.execute("UPDATE imports SET state = ? WHERE state = ?",
                           [.text(HistoryImportState.interrupted.rawValue), .text(HistoryImportState.running.rawValue)])
        }
        let vault = HistoryAudioVault(directory: audio, limits: limits)
        database = db
        self.vault = vault
        var digests = Set<String>()
        try db.query("SELECT DISTINCT digest FROM clips") { digests.insert($0.text(0)) }
        vault.prune(keeping: digests)
        return db
    }

    /// `Limitless History` inside the support folder, at the support folder's real path, so SQLite can open
    /// the file with `SQLITE_OPEN_NOFOLLOW`. It must be a real folder, never a link.
    private func prepareDirectory() throws -> URL {
        let files = FileManager.default
        if !files.fileExists(atPath: support.path) {
            try files.createDirectory(at: support, withIntermediateDirectories: true)
        }
        guard let real = realpath(support.path, nil) else {
            throw HistoryStoreError.unavailable("Keeper's support folder could not be opened.")
        }
        let container = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        let folder = try prepareFolder(container.appending(path: Self.folderName, directoryHint: .isDirectory))
        var values = URLResourceValues()
        values.isExcludedFromBackup = !includeInBackup
        var marked = folder
        try marked.setResourceValues(values)
        return folder
    }

    private func prepareFolder(_ folder: URL) throws -> URL {
        let files = FileManager.default
        if let attributes = try? files.attributesOfItem(atPath: folder.path) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw HistoryStoreError.unavailable("\(folder.lastPathComponent) is not a folder inside Keeper's support folder.")
            }
            return folder
        }
        try checkpoint("history.directory.create")
        #if os(iOS)
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        #else
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        #endif
        return folder
    }

    private func checkFile(_ file: URL) throws {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return }
        let links = (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1
        guard attributes[.type] as? FileAttributeType == .typeRegular, links == 1 else {
            throw HistoryStoreError.unavailable("The Limitless history is not a regular file, so Keeper won't open it.")
        }
    }

    enum FileState: Equatable { case current, empty, unusable }

    static let requiredTables: Set<String> = ["imports", "days", "entries", "segments", "segment_fts", "clips"]

    private func state(of db: HistoryDatabase) throws -> FileState {
        do {
            var version: Int64 = -1
            try db.query("PRAGMA user_version") { version = $0.integer(0) }
            var tables: Set<String> = []
            try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert($0.text(0)) }
            if version == 0 && tables.isEmpty { return .empty }
            guard version == Int64(Self.schemaVersion), tables.isSuperset(of: Self.requiredTables) else { return .unusable }
            var check = ""
            try db.query("PRAGMA quick_check") { if check.isEmpty { check = $0.text(0) } }
            return check == "ok" ? .current : .unusable
        } catch let failure as HistorySQLiteFailure {
            guard failure.meansDamaged else { throw failure }
            return .unusable
        }
    }

    private static let journalSuffixes = ["-journal", "-wal", "-shm"]

    /// Keep the original audio with its database. The replacement database starts with no
    /// references, so its normal orphan cleanup must only see a fresh audio directory.
    private func setFileAside(_ file: URL, audio: URL, in folder: URL) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let stamp = formatter.string(from: now())
        var base = "history-set-aside-\(stamp)"
        var attempt = 1
        let files = FileManager.default
        let suffixes = [".audio", ".sqlite3"] + Self.journalSuffixes.map { ".sqlite3" + $0 }
        while suffixes.contains(where: { files.fileExists(atPath: folder.appending(path: base + $0).path) }) {
            attempt += 1
            base = "history-set-aside-\(stamp)-\(attempt)"
        }
        try checkpoint("history.setAside")
        var moved: [(URL, URL)] = []
        func move(_ source: URL, _ suffix: String) throws {
            let destination = folder.appending(path: base + suffix)
            try files.moveItem(at: source, to: destination)
            moved.append((source, destination))
        }
        do {
            try move(audio, ".audio")
            for suffix in Self.journalSuffixes {
                let companion = folder.appending(path: Self.fileName + suffix)
                if files.fileExists(atPath: companion.path) { try move(companion, ".sqlite3" + suffix) }
            }
            try move(file, ".sqlite3")
        } catch {
            for (source, destination) in moved.reversed() { try? files.moveItem(at: destination, to: source) }
            throw error
        }
        setAside.append(base + ".sqlite3")
    }

    private func migrate(_ db: HistoryDatabase) throws {
        try transaction(db, step: "history.migrate.1.commit") {
            try db.execute("""
                CREATE TABLE imports (
                    id TEXT PRIMARY KEY NOT NULL,
                    started REAL NOT NULL,
                    finished REAL,
                    state TEXT NOT NULL,
                    report TEXT NOT NULL
                )
                """)
            try db.execute("""
                CREATE TABLE days (
                    day TEXT NOT NULL,
                    state TEXT NOT NULL CHECK (state IN ('complete', 'incomplete')),
                    time_zone TEXT NOT NULL,
                    import_id TEXT NOT NULL,
                    entries INTEGER NOT NULL,
                    PRIMARY KEY (day, time_zone)
                )
                """)
            try db.execute("""
                CREATE TABLE entries (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    start REAL NOT NULL,
                    end REAL NOT NULL,
                    source_day TEXT NOT NULL,
                    time_zone TEXT,
                    complete INTEGER NOT NULL,
                    updated REAL,
                    content_hash TEXT NOT NULL,
                    import_id TEXT NOT NULL
                )
                """)
            try db.execute("CREATE INDEX entries_by_start ON entries (start)")
            try db.execute("CREATE INDEX entries_by_day ON entries (source_day, complete)")
            try db.execute("""
                CREATE TABLE segments (
                    id INTEGER PRIMARY KEY,
                    entry_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    depth INTEGER NOT NULL,
                    speaker TEXT,
                    start REAL,
                    end REAL,
                    text TEXT NOT NULL,
                    hash TEXT NOT NULL,
                    UNIQUE (entry_id, ordinal)
                )
                """)
            try db.execute("CREATE VIRTUAL TABLE segment_fts USING fts5(text, tokenize='unicode61 remove_diacritics 2')")
            try db.execute("""
                CREATE TABLE clips (
                    window_start INTEGER NOT NULL,
                    window_end INTEGER NOT NULL,
                    digest TEXT NOT NULL,
                    bytes INTEGER NOT NULL,
                    source_day TEXT NOT NULL,
                    import_id TEXT NOT NULL,
                    PRIMARY KEY (window_start, window_end)
                )
                """)
            try db.execute("CREATE INDEX clips_by_end ON clips (window_end)")
            try db.execute("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    // MARK: Transactions

    private func transaction(_ db: HistoryDatabase, step: String, _ body: () throws -> Void) throws {
        do {
            try db.execute("BEGIN IMMEDIATE")
        } catch {
            throw mapped(error)
        }
        do {
            try body()
            try checkpoint(step)
            try db.execute("COMMIT")
        } catch {
            rollBack(db)
            throw mapped(error)
        }
    }

    private func read(_ db: HistoryDatabase, _ body: () throws -> Void) throws {
        do {
            try db.execute("BEGIN")
        } catch {
            throw mapped(error)
        }
        do {
            try body()
            try db.execute("COMMIT")
        } catch {
            rollBack(db)
            throw mapped(error)
        }
    }

    /// A ROLLBACK that fails, or leaves the connection inside a transaction, drops the connection, so no
    /// later write runs inside the failed one's transaction.
    private func rollBack(_ db: HistoryDatabase) {
        let rolledBack = (try? db.execute("ROLLBACK")) != nil
        if !rolledBack || !db.isAutocommit {
            database = nil
            vault = nil
        }
    }

    private func mapped(_ error: any Error) -> any Error {
        if let failure = error as? HistorySQLiteFailure {
            if failure.meansDamaged {
                database = nil
                vault = nil
            }
            return failure.meansFull ? HistoryStoreError.full : HistoryStoreError.unavailable(failure.detail)
        }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return HistoryStoreError.full }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return HistoryStoreError.full }
        return error
    }
}
#endif
