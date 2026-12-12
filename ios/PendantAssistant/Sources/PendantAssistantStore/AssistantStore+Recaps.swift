#if canImport(SQLite3)
import Foundation
import PendantAssistant
import PendantModels

// Phase 4b-1: recaps and scheduled prompts in `assistant.sqlite3`, schema version 3 (docs/keeper-ai-design.md
// §18). The schedules are the owner's and the history is what Keeper told them, so both live here, backed up, and
// are never rebuilt. Each write is one transaction with its own fault step (`AssistantStoreFaultTests`):
//
// - `recap_schedules`: one row per schedule: kind, title, prompt, local hour and minute, weekdays, the day it
//   reads, whether it is on, when it was made and changed, and when it starts.
// - `recap_entries`: one row per run, unique per schedule and local date (`one_entry_per_occurrence`), so a second
//   trigger or a late transcript updates it in place: the schedule's title and prompt then, the covered day, when
//   it was due, made and changed, what made it (`made_by`), its state, writer, model, fingerprint, whether it waits
//   to be announced, and its body as JSON (items, answer, citations and their sources).
// - `recap_entry_sources`: every recording an entry draws on, so a Private mark finds its entries.

// - recap_deleted_runs: only the schedule ID and day of each run the owner removed.
extension AssistantStore: RecapStore {
    /// Creates version 3's tables. `checkpoint` runs between them (the fault harness's step
    /// `assistant.migrate.3.tables`).
    static func createRecapTables(_ db: StoreDatabase, checkpoint: (String) throws -> Void = { _ in }) throws {
        try db.execute("""
            CREATE TABLE recap_schedules (
                id TEXT PRIMARY KEY NOT NULL,
                kind TEXT NOT NULL CHECK (kind IN ('recap', 'prompt')),
                title TEXT NOT NULL,
                prompt TEXT NOT NULL,
                hour INTEGER NOT NULL,
                minute INTEGER NOT NULL,
                weekdays TEXT NOT NULL,
                coverage TEXT NOT NULL,
                enabled INTEGER NOT NULL,
                created REAL NOT NULL,
                updated REAL NOT NULL,
                start REAL NOT NULL
            )
            """)
        try checkpoint("assistant.migrate.3.tables")
        try db.execute("""
            CREATE TABLE recap_entries (
                id TEXT PRIMARY KEY NOT NULL,
                schedule_id TEXT NOT NULL,
                occurrence TEXT NOT NULL,
                kind TEXT NOT NULL CHECK (kind IN ('recap', 'prompt')),
                title TEXT NOT NULL,
                prompt TEXT NOT NULL,
                covered_day TEXT NOT NULL,
                due REAL NOT NULL,
                created REAL NOT NULL,
                updated REAL NOT NULL,
                made_by TEXT NOT NULL,
                state TEXT NOT NULL,
                writer TEXT NOT NULL,
                model_id TEXT,
                fingerprint TEXT NOT NULL,
                notify_pending INTEGER NOT NULL DEFAULT 0,
                body TEXT NOT NULL
            )
            """)
        try db.execute("CREATE UNIQUE INDEX one_entry_per_occurrence ON recap_entries (schedule_id, occurrence)")
        try db.execute("""
            CREATE TABLE recap_entry_sources (
                entry_id TEXT NOT NULL,
                recording_id TEXT NOT NULL,
                PRIMARY KEY (entry_id, recording_id)
            )
            """)
        try db.execute("CREATE INDEX recap_entry_sources_by_recording ON recap_entry_sources (recording_id)")
        try db.execute("""
            CREATE TABLE recap_deleted_runs (
                schedule_id TEXT NOT NULL,
                occurrence TEXT NOT NULL,
                PRIMARY KEY (schedule_id, occurrence)
            )
            """)
        try db.execute("PRAGMA user_version = 3")
    }

    // MARK: Schedules

    public func recapSchedules() throws -> [RecapSchedule] {
        let db = try requireOpen()
        var found: [RecapSchedule] = []
        try read(db) {
            try db.query("""
                SELECT id, kind, title, prompt, hour, minute, weekdays, coverage, enabled, created, updated, start
                FROM recap_schedules ORDER BY created, id
                """) { row in
                // A row this build can't read (a newer kind) is left out, never guessed at.
                guard let kind = RecapKind(rawValue: row.text(1)), let coverage = RecapCoverage(rawValue: row.text(7)),
                      let days = try? Self.decoder.decode([Int].self, from: Data(row.text(6).utf8)) else { return }
                found.append(RecapSchedule(id: row.text(0), kind: kind, title: row.text(2), prompt: row.text(3),
                                           hour: Int(row.integer(4)), minute: Int(row.integer(5)), weekdays: Set(days),
                                           coverage: coverage, enabled: row.integer(8) != 0,
                                           created: Date(timeIntervalSinceReferenceDate: row.real(9)),
                                           updated: Date(timeIntervalSinceReferenceDate: row.real(10)),
                                           start: Date(timeIntervalSinceReferenceDate: row.real(11))))
            }
        }
        return found
    }

    public func saveRecapSchedule(_ schedule: RecapSchedule) throws {
        let db = try requireOpen()
        let days = try Self.json(schedule.weekdays.sorted())
        try transaction(db, step: "assistant.recap.schedule.save.commit") {
            try db.execute("""
                INSERT OR REPLACE INTO recap_schedules
                    (id, kind, title, prompt, hour, minute, weekdays, coverage, enabled, created, updated, start)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(schedule.id), .text(schedule.kind.rawValue), .text(schedule.title), .text(schedule.prompt),
                      .integer(Int64(schedule.hour)), .integer(Int64(schedule.minute)), .text(days),
                      .text(schedule.coverage.rawValue), .integer(schedule.enabled ? 1 : 0),
                      .real(schedule.created.timeIntervalSinceReferenceDate), .real(schedule.updated.timeIntervalSinceReferenceDate),
                      .real(schedule.start.timeIntervalSinceReferenceDate)])
        }
    }

    public func deleteRecapSchedule(_ id: String) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.recap.schedule.delete.commit") {
            try db.execute("DELETE FROM recap_schedules WHERE id = ?", [.text(id)])
        }
    }

    // MARK: History

    public func recapEntries() throws -> [RecapEntry] {
        let db = try requireOpen()
        var found: [RecapEntry] = []
        try read(db) { found = try readEntries(db, where: "1", []) }
        return found
    }

    public func recapEntry(_ id: String) throws -> RecapEntry? {
        let db = try requireOpen()
        var found: [RecapEntry] = []
        try read(db) { found = try readEntries(db, where: "id = ?", [.text(id)]) }
        return found.first
    }

    @discardableResult
    public func storeRecapEntry(_ entry: RecapEntry, stillCurrent: @escaping @Sendable () -> Bool) throws -> RecapStored {
        let db = try requireOpen()
        let body = try Self.json(entry.body)
        var stored = RecapStored(id: entry.id, added: true)
        try transaction(db, step: "assistant.recap.entry.commit", stillCurrent: stillCurrent) {
            // A run may have started before the owner deleted this entry.
            try db.query("SELECT 1 FROM recap_deleted_runs WHERE schedule_id = ? AND occurrence = ?",
                         [.text(entry.scheduleID), .text(entry.occurrence)]) { _ in throw RecapRunDeleted() }
            var existing: String?
            try db.query("SELECT id FROM recap_entries WHERE schedule_id = ? AND occurrence = ?",
                         [.text(entry.scheduleID), .text(entry.occurrence)]) { existing = $0.text(0) }
            if let existing {
                // The same run again (another trigger, a late transcript): its contents change, never its ID, when
                // it was made, what made it, or whether it waits to be announced.
                stored = RecapStored(id: existing, added: false)
                try db.execute("""
                    UPDATE recap_entries SET kind = ?, title = ?, prompt = ?, covered_day = ?, due = ?, updated = ?, state = ?,
                        writer = ?, model_id = ?, fingerprint = ?, body = ?
                    WHERE id = ?
                    """, [.text(entry.kind.rawValue), .text(entry.title), .text(entry.prompt), .text(entry.coveredDay),
                          .real(entry.due.timeIntervalSinceReferenceDate), .real(entry.updated.timeIntervalSinceReferenceDate),
                          .text(entry.state.rawValue), .text(entry.writer), .optional(entry.modelID), .text(entry.fingerprint),
                          .text(body), .text(existing)])
                try db.execute("DELETE FROM recap_entry_sources WHERE entry_id = ?", [.text(existing)])
            } else {
                try db.execute("""
                    INSERT INTO recap_entries (id, schedule_id, occurrence, kind, title, prompt, covered_day, due, created, updated,
                        made_by, state, writer, model_id, fingerprint, notify_pending, body)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.text(entry.id), .text(entry.scheduleID), .text(entry.occurrence), .text(entry.kind.rawValue),
                          .text(entry.title), .text(entry.prompt), .text(entry.coveredDay),
                          .real(entry.due.timeIntervalSinceReferenceDate), .real(entry.created.timeIntervalSinceReferenceDate),
                          .real(entry.updated.timeIntervalSinceReferenceDate), .text(entry.trigger.rawValue),
                          .text(entry.state.rawValue), .text(entry.writer), .optional(entry.modelID), .text(entry.fingerprint),
                          .integer(entry.notifyPending ? 1 : 0), .text(body)])
            }
            try insertSources(of: stored.id, entry.body.recordings, in: db)
        }
        return stored
    }

    public func deleteRecapEntry(_ id: String) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.recap.entry.delete.commit") {
            try db.execute("""
                INSERT OR IGNORE INTO recap_deleted_runs (schedule_id, occurrence)
                SELECT schedule_id, occurrence FROM recap_entries WHERE id = ?
                """, [.text(id)])
            try db.execute("DELETE FROM recap_entry_sources WHERE entry_id = ?", [.text(id)])
            try db.execute("DELETE FROM recap_entries WHERE id = ?", [.text(id)])
        }
    }

    public func deletedRecapRuns() throws -> [String: Set<String>] {
        let db = try requireOpen()
        var runs: [String: Set<String>] = [:]
        try read(db) {
            try db.query("SELECT schedule_id, occurrence FROM recap_deleted_runs") { row in
                runs[row.text(0), default: []].insert(row.text(1))
            }
        }
        return runs
    }

    public func markRecapsAnnounced(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let db = try requireOpen()
        try transaction(db, step: "assistant.recap.announce.commit") {
            for id in ids.sorted() {
                try db.execute("UPDATE recap_entries SET notify_pending = 0 WHERE id = ?", [.text(id)])
            }
        }
    }

    public func recapEntryRecordings() throws -> Set<String> {
        let db = try requireOpen()
        var found: Set<String> = []
        try read(db) {
            try db.query("SELECT DISTINCT recording_id FROM recap_entry_sources") { _ = found.insert($0.text(0)) }
        }
        return found
    }

    @discardableResult
    public func removeRecapText(_ removal: RecapRemoval) throws -> Int {
        let marked = removal.recordings
        guard !marked.isEmpty else { return 0 }
        let db = try requireOpen()
        var changed = 0
        try transaction(db, step: "assistant.recap.purge.commit") {
            // Read again under the write lock: an entry stored since the marks were judged is caught too.
            var ids: Set<String> = []
            for recording in marked.sorted() {
                try db.query("SELECT entry_id FROM recap_entry_sources WHERE recording_id = ?", [.text(recording)]) { _ = ids.insert($0.text(0)) }
            }
            for id in ids.sorted() {
                guard let entry = try readEntries(db, where: "id = ?", [.text(id)]).first else {
                    // A row this build can't read draws on a marked recording: it goes whole.
                    try db.execute("DELETE FROM recap_entry_sources WHERE entry_id = ?", [.text(id)])
                    try db.execute("DELETE FROM recap_entries WHERE id = ?", [.text(id)])
                    changed += 1
                    continue
                }
                let body = removal.applying(to: entry.body)
                guard body != entry.body else { continue }
                try db.execute("UPDATE recap_entries SET fingerprint = '', body = ? WHERE id = ?", [.text(try Self.json(body)), .text(id)])
                try db.execute("DELETE FROM recap_entry_sources WHERE entry_id = ?", [.text(id)])
                try insertSources(of: id, body.recordings, in: db)
                changed += 1
            }
        }
        return changed
    }

    // MARK: Rows

    private func insertSources(of entryID: String, _ recordings: Set<String>, in db: StoreDatabase) throws {
        for recording in recordings.sorted() {
            try db.execute("INSERT OR IGNORE INTO recap_entry_sources (entry_id, recording_id) VALUES (?, ?)",
                           [.text(entryID), .text(recording)])
        }
    }

    /// Entries matching `condition`, newest run first. A row this build can't read is left out.
    private func readEntries(_ db: StoreDatabase, where condition: String, _ arguments: [StoreValue]) throws -> [RecapEntry] {
        var found: [RecapEntry] = []
        try db.query("""
            SELECT id, schedule_id, occurrence, kind, title, prompt, covered_day, due, created, updated, made_by, state, writer,
                model_id, fingerprint, notify_pending, body
            FROM recap_entries WHERE \(condition) ORDER BY due DESC, schedule_id, id
            """, arguments) { row in
            guard let kind = RecapKind(rawValue: row.text(3)), let trigger = RecapTrigger(rawValue: row.text(10)),
                  let state = RecapEntryState(rawValue: row.text(11)),
                  let body = try? Self.decoder.decode(RecapBody.self, from: Data(row.text(16).utf8)) else { return }
            found.append(RecapEntry(id: row.text(0), scheduleID: row.text(1), occurrence: row.text(2), kind: kind, title: row.text(4),
                                    prompt: row.text(5), coveredDay: row.text(6),
                                    due: Date(timeIntervalSinceReferenceDate: row.real(7)),
                                    created: Date(timeIntervalSinceReferenceDate: row.real(8)),
                                    updated: Date(timeIntervalSinceReferenceDate: row.real(9)), trigger: trigger, state: state,
                                    writer: row.text(12), modelID: row.optionalText(13), fingerprint: row.text(14),
                                    notifyPending: row.integer(15) != 0, body: body))
        }
        return found
    }
}
#endif
