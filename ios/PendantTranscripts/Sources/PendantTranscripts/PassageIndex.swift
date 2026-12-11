import CryptoKit
import Foundation

// Phase 3a (docs/keeper-ai-design.md §5.2): a passage-level index for Ask's retrieval, in the same
// `transcript-search.sqlite3` as the phrase-search index and built from the same JSON. One row per
// passage: a transcript segment with words, as Today and the daily Markdown show it. `passages` holds
// each passage's recording ID, position, audio offsets, day and start; `passage_fts` holds its words
// under the same row ID. Both change only inside the transactions that already change the words
// (`save.index.commit`, `rebuild.staging.commit`), so a full disk or a kill leaves the old rows or the
// new ones, never a mix, and adds no write step of its own.
//
// Tokenizer: `unicode61 remove_diacritics 2`. It folds case and removes diacritics, so "Mañana" matches
// "manana" and "Lopez" matches "López", which Spanish needs (transcription language, Phase 1). There
// is no stemmer: SQLite's Porter stemmer is English-only and would cut Spanish words wrongly, so
// "lease" does not match "leases". Retrieval ORs the question's words, so a near form in the question
// still finds passages through its other words.

/// One indexed passage, read from the passage index. Offsets are seconds into the recording's audio,
/// as `TranscriptSegment` holds them.
public struct TranscriptPassage: Sendable, Equatable, Hashable {
    public let recordingID: String
    /// The passage's position among its recording's passages, from 0. Neighbours differ by one.
    public let ordinal: Int
    public let startOffset: TimeInterval
    public let endOffset: TimeInterval
    /// The `yyyy-MM-dd` day the passage starts on, in the store's zone (`TranscriptStore.timeZone`), by
    /// the same rule Today and the daily Markdown use.
    public let day: String
    /// When the passage starts.
    public let date: Date
    /// The passage's words with runs of white space made single spaces, as Today shows them.
    public let text: String
    /// The recording's source revision (`RecordingRevision.revision`) when the transcript was saved
    /// with one, else nil.
    public let sourceRevision: String?

    /// SHA-256 of the recording ID, offsets and text, in hex. A citation keeps it, so a later read can
    /// tell that the passage behind it changed ("source changed").
    public var hash: String {
        let canonical = "\(recordingID)\n\(startOffset)\n\(endOffset)\n\(text)"
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Passages read from the index, and whether the index held every saved transcript's passages when
/// they were read. It does not while the projections are out of date and a rebuild cannot finish
/// (an index written before phase 3a, with no room to rebuild it): the read then uses the index in
/// place, as phrase search does, which may hold few passages or none.
public struct TranscriptPassageResults: Sendable, Equatable {
    public let passages: [TranscriptPassage]
    public let complete: Bool
}

/// The rows a transcript adds to the passage index, before they are written.
struct PassageRow: Equatable {
    let ordinal: Int
    let startOffset: TimeInterval
    let endOffset: TimeInterval
    let day: String
    let date: Date
    let text: String
}

extension TranscriptIndex {
    /// The passage tables. `IF NOT EXISTS`, so a save into an index written before phase 3a adds them in
    /// its own transaction; the stamp then stays absent until a rebuild fills them for every transcript.
    func createPassageSchema() throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS passages (
                passage_id INTEGER PRIMARY KEY,
                recording_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_offset TEXT NOT NULL,
                end_offset TEXT NOT NULL,
                day TEXT NOT NULL,
                start_date TEXT NOT NULL,
                UNIQUE (recording_id, ordinal)
            )
            """)
        try db.execute("CREATE INDEX IF NOT EXISTS passages_by_day ON passages (day)")
        try db.execute(
            "CREATE VIRTUAL TABLE IF NOT EXISTS passage_fts USING fts5(body, tokenize='unicode61 remove_diacritics 2')")
    }

    /// Whether this index has the passage tables.
    func hasPassageTables() throws -> Bool {
        var found = 0
        try db.query("SELECT count(*) FROM sqlite_master WHERE name IN ('passages', 'passage_fts')") {
            found = Int(SQLiteDatabase.int64($0, 0))
        }
        return found == 2
    }

    /// Replace a recording's passages, inside the caller's transaction. Offsets and dates are stored as
    /// Swift's shortest round-trip text, so they read back exactly.
    func replacePassages(of recordingID: String, with rows: [PassageRow]) throws {
        try removePassages(of: recordingID)
        for row in rows {
            try db.execute("""
                INSERT INTO passages (recording_id, ordinal, start_offset, end_offset, day, start_date)
                VALUES (?, CAST(? AS INTEGER), ?, ?, ?, ?)
                """, [recordingID, String(row.ordinal), String(row.startOffset), String(row.endOffset), row.day,
                      String(row.date.timeIntervalSinceReferenceDate)])
            try db.execute("""
                INSERT INTO passage_fts (rowid, body)
                SELECT passage_id, ? FROM passages WHERE recording_id = ? AND ordinal = CAST(? AS INTEGER)
                """, [row.text, recordingID, String(row.ordinal)])
        }
    }

    func removePassages(of recordingID: String) throws {
        try db.execute("DELETE FROM passage_fts WHERE rowid IN (SELECT passage_id FROM passages WHERE recording_id = ?)",
                       [recordingID])
        try db.execute("DELETE FROM passages WHERE recording_id = ?", [recordingID])
    }

    /// Passages whose words match the FTS5 `match` expression, best first by bm25, then latest day
    /// first, on days in `days` (inclusive) when given.
    func passages(matching match: String, days: ClosedRange<String>?, limit: Int) throws -> [TranscriptPassage] {
        guard limit > 0 else { return [] }
        var arguments = [match]
        var dayFilter = ""
        if let days {
            dayFilter = "WHERE p.day >= ? AND p.day <= ?"
            arguments += [days.lowerBound, days.upperBound]
        }
        arguments.append(String(limit))
        return try readPassages("""
            SELECT p.recording_id, p.ordinal, p.start_offset, p.end_offset, p.day, p.start_date, f.body, r.revision
            FROM (SELECT rowid, body, bm25(passage_fts) AS score FROM passage_fts WHERE passage_fts MATCH ?) f
            JOIN passages p ON p.passage_id = f.rowid
            LEFT JOIN recordings r ON r.id = p.recording_id
            \(dayFilter)
            ORDER BY f.score, p.day DESC, p.passage_id
            LIMIT CAST(? AS INTEGER)
            """, arguments)
    }

    /// A recording's passages with ordinals in `ordinals`, in order.
    func passages(ofRecording recordingID: String, ordinals: ClosedRange<Int>) throws -> [TranscriptPassage] {
        try readPassages("""
            SELECT p.recording_id, p.ordinal, p.start_offset, p.end_offset, p.day, p.start_date, f.body, r.revision
            FROM passages p
            JOIN passage_fts f ON f.rowid = p.passage_id
            LEFT JOIN recordings r ON r.id = p.recording_id
            WHERE p.recording_id = ? AND p.ordinal >= CAST(? AS INTEGER) AND p.ordinal <= CAST(? AS INTEGER)
            ORDER BY p.ordinal
            """, [recordingID, String(ordinals.lowerBound), String(ordinals.upperBound)])
    }

    /// Every recording that has passages, for tests.
    func passageRecordingIDs() throws -> Set<String> {
        var result: Set<String> = []
        try db.query("SELECT DISTINCT recording_id FROM passages") { result.insert(SQLiteDatabase.text($0, 0)) }
        return result
    }

    private func readPassages(_ sql: String, _ arguments: [String]) throws -> [TranscriptPassage] {
        var result: [TranscriptPassage] = []
        var revisions: [String: String?] = [:]
        try db.query(sql, arguments) { row in
            try Task.checkCancellation()
            let id = SQLiteDatabase.text(row, 0)
            guard let start = Double(SQLiteDatabase.text(row, 2)), let end = Double(SQLiteDatabase.text(row, 3)),
                  let date = Double(SQLiteDatabase.text(row, 5)) else { return }
            if revisions[id] == nil {
                let json = SQLiteDatabase.text(row, 7)
                revisions[id] = .some(json.isEmpty ? nil
                    : (try? JSONDecoder().decode(RecordingRevision.self, from: Data(json.utf8)))?.revision)
            }
            result.append(TranscriptPassage(recordingID: id, ordinal: Int(SQLiteDatabase.int64(row, 1)), startOffset: start,
                                            endOffset: end, day: SQLiteDatabase.text(row, 4),
                                            date: Date(timeIntervalSinceReferenceDate: date), text: SQLiteDatabase.text(row, 6),
                                            sourceRevision: revisions[id] ?? nil))
        }
        return result
    }

    /// An FTS5 expression that ORs `terms`, each quoted as a phrase so no word is read as syntax. Terms
    /// with no letter or digit are dropped. Nil when none is left.
    static func anyOf(_ terms: [String]) -> String? {
        let quoted = terms.map { $0.replacingOccurrences(of: "\0", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return quoted.isEmpty ? nil : quoted.joined(separator: " OR ")
    }
}

extension TranscriptStore {
    /// At most this many words are ORed in one passage search.
    public static let maximumPassageTerms = 64

    /// The passages a transcript adds to the index: each segment with words, in order, with the day it
    /// starts on, by the same rule as Today (`read`).
    func passageRows(in transcript: Transcript) -> [PassageRow] {
        var rows: [PassageRow] = []
        for segment in transcript.segments {
            let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !text.isEmpty else { continue }
            let date = transcript.startDate(for: segment)
            rows.append(PassageRow(ordinal: rows.count, startOffset: segment.startOffset, endOffset: segment.endOffset,
                                   day: dayFormat.string(from: date), date: date, text: text))
        }
        return rows
    }

    /// Passages holding any of `terms` (each a word or a phrase), best first by bm25 and then latest day
    /// first, on days in `days` (inclusive `yyyy-MM-dd`) when given. Read-only, apart from bringing the
    /// projections up to date first as `search` does. At most `maximumPassageTerms` terms are used.
    public func passages(matchingAny terms: [String], days: ClosedRange<String>? = nil,
                         limit: Int = 50) throws -> TranscriptPassageResults {
        guard limit > 0, let match = TranscriptIndex.anyOf(Array(terms.prefix(Self.maximumPassageTerms))) else {
            return TranscriptPassageResults(passages: [], complete: true)
        }
        return try readPassageIndex { try $0.passages(matching: match, days: days, limit: limit) }
    }

    /// Passages holding `phrase` as consecutive words, as phrase search matches it, best first, on days
    /// in `days` when given. Ask's person scope reads a name's mentions with it.
    public func passages(mentioning phrase: String, days: ClosedRange<String>? = nil,
                         limit: Int = 500) throws -> TranscriptPassageResults {
        guard limit > 0, let match = TranscriptIndex.anyOf([phrase]) else {
            return TranscriptPassageResults(passages: [], complete: true)
        }
        return try readPassageIndex { try $0.passages(matching: match, days: days, limit: limit) }
    }

    /// A recording's passages with ordinals in `ordinals`, in order: a hit's neighbours.
    public func passages(ofRecording recordingID: String, ordinals: ClosedRange<Int>) throws -> TranscriptPassageResults {
        try readPassageIndex { try $0.passages(ofRecording: recordingID, ordinals: ordinals) }
    }

    /// Bring the projections up to date as every read does, then read the passage index. With the
    /// projections not current, read the index in place and report it may be incomplete.
    private func readPassageIndex(_ read: (TranscriptIndex) throws -> [TranscriptPassage]) throws -> TranscriptPassageResults {
        try Task.checkCancellation()
        let current = try ensureProjections()
        let index = try TranscriptIndex(url: database, create: false)
        guard try index.hasPassageTables() else { return TranscriptPassageResults(passages: [], complete: false) }
        return TranscriptPassageResults(passages: try read(index), complete: current)
    }

    /// Recordings that have passages in the index, for tests.
    func passageRecordingIDs() throws -> Set<String> {
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        return try index.hasPassageTables() ? index.passageRecordingIDs() : []
    }
}
