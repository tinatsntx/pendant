import Foundation

/// One search match with the transcript it is in and the segments it covers, read together
/// (`TranscriptStore.searchMatches`).
public struct TranscriptSearchMatch: Sendable {
    /// The recording the match was found under, which the saved transcript should name too
    /// (`transcript.recordingID`). Keeper treats a transcript that names another as untrusted.
    public let recordingID: String
    public let transcript: Transcript
    public let segments: [TranscriptSegment]
    /// The version of the saved transcript the segments were read from (`TranscriptSnapshot.version`).
    public let version: String
}

public struct TranscriptSearchHit: Equatable, Sendable {
    public let recordingID: String
    /// The start offset of the segment the match starts in.
    public let offsetSeconds: TimeInterval
    public let snippet: String
    /// The start offset of the segment the match ends in. A phrase can run across segments.
    public let endOffsetSeconds: TimeInterval

    init(recordingID: String, offsetSeconds: TimeInterval, snippet: String, endOffsetSeconds: TimeInterval? = nil) {
        self.recordingID = recordingID
        self.offsetSeconds = offsetSeconds
        self.snippet = snippet
        self.endOffsetSeconds = endOffsetSeconds ?? offsetSeconds
    }
}

/// The words the index holds for one recording, as stored, so a rebuild can keep them when the
/// recording's JSON is gone or no longer decodes.
struct IndexedWords: Equatable {
    let id: String
    let body: String
    let anchors: String
}

struct TranscriptIndex {
    private struct Anchor: Codable {
        let byteOffset: Int
        let seconds: TimeInterval
    }

    private static let opening: Character = "\u{1}"
    private static let closing: Character = "\u{2}"
    let db: SQLiteDatabase
    /// Passage rows this connection could not read back (damaged at rest), so a read can say it is not
    /// complete rather than look like the end of the matches.
    let passageDamage = PassageReadDamage()

    /// With `create` false, a missing index is an error and no file is created.
    init(url: URL, create: Bool = true) throws {
        db = try SQLiteDatabase(url: url, create: create)
    }

    func createSchema() throws {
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
        try db.execute(Self.carriedOverTable)
    }

    /// Recordings whose words a rebuild kept from the previous index because their JSON was missing or
    /// no longer decoded. They have words and no days, so they are found by search and never feed a day,
    /// a summary or an export. Tracked here, not inferred from day membership.
    private static let carriedOverTable = "CREATE TABLE IF NOT EXISTS carried_over (id TEXT PRIMARY KEY)"

    /// An index written before carried-over words existed gains the table in the same transaction.
    func beginUpdates() throws {
        try db.execute("BEGIN IMMEDIATE")
        try db.execute(Self.carriedOverTable)
    }
    func commitUpdates() throws { try db.execute("COMMIT") }

    func update(_ transcript: Transcript, days: Set<String>) throws {
        let key = [transcript.recordingID]
        try db.execute("INSERT OR IGNORE INTO recordings (id) VALUES (?)", key)
        if let revision = transcript.sourceRevision {
            let json = String(decoding: try JSONEncoder().encode(revision), as: UTF8.self)
            try db.execute("UPDATE recordings SET revision = ? WHERE id = ?", [json] + key)
        } else {
            try db.execute("UPDATE recordings SET revision = NULL WHERE id = ?", key)
        }
        try db.execute("DELETE FROM transcript_fts WHERE rowid = (SELECT rowid FROM recordings WHERE id = ?)", key)
        try db.execute("DELETE FROM transcript_days WHERE recording_id = ?", key)
        try db.execute("DELETE FROM carried_over WHERE id = ?", key)
        for day in days {
            try db.execute("INSERT INTO transcript_days (recording_id, day) VALUES (?, ?)", key + [day])
        }

        var body = ""
        var anchors: [Anchor] = []
        var byteCount = 0
        for segment in transcript.segments {
            let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .replacingOccurrences(of: String(Self.opening), with: " ")
                .replacingOccurrences(of: String(Self.closing), with: " ")
                .replacingOccurrences(of: "\0", with: " ")
            guard !text.isEmpty else { continue }
            if !body.isEmpty {
                body.append(" ")
                byteCount += 1
            }
            anchors.append(Anchor(byteOffset: byteCount, seconds: segment.startOffset))
            body.append(text)
            byteCount += text.utf8.count
        }
        let encoded = String(decoding: try JSONEncoder().encode(anchors), as: UTF8.self)
        try db.execute(
            "INSERT INTO transcript_fts (rowid, body, anchors) SELECT rowid, ?, ? FROM recordings WHERE id = ?",
            [body, encoded, transcript.recordingID]
        )
    }

    /// Every recording the index holds, with its row, passed to `each` as it is read. Read-only. It scans
    /// the table itself, not its UNIQUE index, so damage confined to that index hides no recording. A
    /// failure partway throws after the rows before it were passed.
    func recordingRows(_ each: (Int64, String) -> Void) throws {
        try db.query("SELECT rowid, id FROM recordings NOT INDEXED") {
            each(SQLiteDatabase.int64($0, 0), SQLiteDatabase.text($0, 1))
        }
    }

    /// The words stored at a recording's row, read by row from the words table alone. Read-only.
    func words(atRow row: Int64, of recordingID: String) throws -> IndexedWords? {
        var result: IndexedWords?
        try db.query("SELECT body, anchors FROM transcript_fts WHERE rowid = CAST(? AS INTEGER)", [String(row)]) {
            result = IndexedWords(id: recordingID, body: SQLiteDatabase.text($0, 0), anchors: SQLiteDatabase.text($0, 1))
        }
        return result
    }

    /// Keep a recording's words without days or a revision, so search finds them and automatic
    /// transcription treats the recording as not transcribed. Anchors that do not decode, or are empty
    /// while there are words, become one anchor at the start, so every match is still found.
    func carryOver(_ words: IndexedWords) throws {
        let key = [words.id]
        try db.execute("INSERT OR IGNORE INTO recordings (id) VALUES (?)", key)
        try db.execute("UPDATE recordings SET revision = NULL WHERE id = ?", key)
        try db.execute("INSERT OR IGNORE INTO carried_over (id) VALUES (?)", key)
        try db.execute("DELETE FROM transcript_days WHERE recording_id = ?", key)
        try db.execute("DELETE FROM transcript_fts WHERE rowid = (SELECT rowid FROM recordings WHERE id = ?)", key)
        let decoded = (try? JSONDecoder().decode([Anchor].self, from: Data(words.anchors.utf8))) ?? []
        let usable = !decoded.isEmpty || words.body.isEmpty
        let anchors = usable ? words.anchors : #"[{"byteOffset":0,"seconds":0}]"#
        try db.execute(
            "INSERT INTO transcript_fts (rowid, body, anchors) SELECT rowid, ?, ? FROM recordings WHERE id = ?",
            [words.body, anchors, words.id]
        )
    }

    func carriedOver() throws -> [String] {
        var result: [String] = []
        try db.query("SELECT id FROM carried_over ORDER BY id") { result.append(SQLiteDatabase.text($0, 0)) }
        return result
    }

    /// Whether any recording's words were carried over from a previous index.
    func hasCarriedOver() throws -> Bool {
        var found = false
        try db.query("SELECT 1 FROM carried_over LIMIT 1") { _ in found = true }
        return found
    }

    /// Throws unless every table the reads use can be read.
    func checkReadable() throws {
        for table in ["recordings", "transcript_days", "transcript_fts", "summary_fts"] {
            try db.execute("SELECT 1 FROM \(table) LIMIT 1")
        }
    }

    func days(for recordingID: String) throws -> Set<String> {
        var result: Set<String> = []
        try db.query("SELECT day FROM transcript_days WHERE recording_id = ?", [recordingID]) {
            result.insert(SQLiteDatabase.text($0, 0))
        }
        return result
    }

    func revisions() throws -> [String: RecordingRevision] {
        var revisions: [String: RecordingRevision] = [:]
        try db.query("SELECT id, revision FROM recordings WHERE revision IS NOT NULL") { row in
            try Task.checkCancellation()
            let json = Data(SQLiteDatabase.text(row, 1).utf8)
            revisions[SQLiteDatabase.text(row, 0)] = try JSONDecoder().decode(RecordingRevision.self, from: json)
        }
        return revisions
    }

    func recordings(for day: String) throws -> [String] {
        var result: [String] = []
        try db.query("SELECT recording_id FROM transcript_days WHERE day = ?", [day]) {
            result.append(SQLiteDatabase.text($0, 0))
        }
        return result
    }

    /// The day index is committed with the transcript, long before a daily note
    /// or conversation summary exists. No audio, FTS text or model output here.
    func conversationDays() throws -> [TranscriptCalendarDay] {
        var result: [TranscriptCalendarDay] = []
        try db.query("SELECT day, count(*) FROM transcript_days GROUP BY day ORDER BY day DESC") { row in
            try Task.checkCancellation()
            let day = SQLiteDatabase.text(row, 0)
            guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
                  let count = Int(SQLiteDatabase.text(row, 1)), count > 0 else { return }
            result.append(TranscriptCalendarDay(day: day, recordings: count))
        }
        return result
    }

    /// Row insertion order follows recognition, which can run newest first or
    /// catch up weeks later. Pick by recording time, then re-read the actual JSON.
    func latestRecordings(on day: String, limit: Int) throws -> [String] {
        var entries: [(String, Date)] = []
        try db.query("""
            SELECT r.id, r.revision FROM transcript_days AS d JOIN recordings AS r
            ON r.id = d.recording_id WHERE d.day = ? AND r.revision IS NOT NULL
            """, [day]) { row in
            try Task.checkCancellation()
            let json = Data(SQLiteDatabase.text(row, 1).utf8)
            guard let revision = try? JSONDecoder().decode(RecordingRevision.self, from: json) else { return }
            entries.append((SQLiteDatabase.text(row, 0), revision.start))
        }
        return entries.sorted { ($0.1, $0.0) > ($1.1, $1.0) }.prefix(max(0, limit)).map { $0.0 }
    }

    func replaceSummary(_ summary: DailySummary?, for day: String) throws {
        try db.execute("DELETE FROM summary_fts WHERE day = ?", [day])
        if let summary {
            try db.execute("INSERT INTO summary_fts (day, body) VALUES (?, ?)", [day, summary.text])
        }
    }

    func days(summarized: Bool) throws -> [String] {
        let sql = summarized ? "SELECT day FROM summary_fts ORDER BY day DESC" : """
            SELECT DISTINCT day FROM transcript_days
            EXCEPT SELECT day FROM summary_fts ORDER BY day
            """
        var days: [String] = []
        try db.query(sql) { days.append(SQLiteDatabase.text($0, 0)) }
        return days
    }

    func searchSummaries(_ query: String, limit: Int) throws -> [DailySummaryMatch] {
        let phrase = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        var matches: [DailySummaryMatch] = []
        try db.query("""
            SELECT day, snippet(summary_fts, 1, '', '', '…', 20) FROM summary_fts
            WHERE summary_fts MATCH ? ORDER BY rank, day DESC LIMIT ?
            """, [phrase, String(limit)]) {
            matches.append(DailySummaryMatch(day: SQLiteDatabase.text($0, 0), snippet: SQLiteDatabase.text($0, 1)))
        }
        return matches
    }

    func search(_ query: String, limit: Int) throws -> [TranscriptSearchHit] {
        guard limit > 0, query.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        let phrase = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let sql = """
            SELECT r.id, f.anchors, highlight(transcript_fts, 0, char(1), char(2))
            FROM transcript_fts f JOIN recordings r ON r.rowid = f.rowid
            WHERE transcript_fts MATCH ?
            ORDER BY rank, r.id
            LIMIT ?
            """
        var hits: [TranscriptSearchHit] = []
        try db.query(sql, [phrase, String(limit)]) { row in
            try Task.checkCancellation()
            guard hits.count < limit else { return }
            let id = SQLiteDatabase.text(row, 0)
            let data = Data(SQLiteDatabase.text(row, 1).utf8)
            let anchors = try JSONDecoder().decode([Anchor].self, from: data)
            let marked = SQLiteDatabase.text(row, 2)
            hits.append(contentsOf: Self.hits(in: marked, anchors: anchors, id: id, limit: limit - hits.count))
        }
        return hits
    }

    private static func hits(in marked: String, anchors: [Anchor], id: String, limit: Int) -> [TranscriptSearchHit] {
        guard !anchors.isEmpty else { return [] }
        var hits: [TranscriptSearchHit] = []
        var cursor = marked.startIndex
        var byteOffset = 0
        var anchorIndex = 0
        while hits.count < limit,
              let start = marked[cursor...].firstIndex(of: opening),
              let end = marked[start...].firstIndex(of: closing) {
            let matchStart = marked.index(after: start)
            byteOffset += marked[cursor..<start].utf8.count
            while anchorIndex + 1 < anchors.count, anchors[anchorIndex + 1].byteOffset <= byteOffset {
                anchorIndex += 1
            }
            let before = marked[..<start].suffix(55).filter(Self.isContent)
            let after = marked[marked.index(after: end)...].prefix(55).filter(Self.isContent)
            let match = marked[matchStart..<end]
            var snippet = (String(before) + String(match) + String(after)).trimmingCharacters(in: .whitespaces)
            if marked[..<start].suffix(56).count > 55 { snippet = "…" + snippet }
            if marked[marked.index(after: end)...].prefix(56).count > 55 { snippet += "…" }
            // The segment holding the match's last byte.
            let lastByte = byteOffset + max(0, match.utf8.count - 1)
            var endIndex = anchorIndex
            while endIndex + 1 < anchors.count, anchors[endIndex + 1].byteOffset <= lastByte {
                endIndex += 1
            }
            hits.append(TranscriptSearchHit(recordingID: id, offsetSeconds: anchors[anchorIndex].seconds, snippet: snippet,
                                            endOffsetSeconds: anchors[endIndex].seconds))
            byteOffset += match.utf8.count
            cursor = marked.index(after: end)
        }
        return hits
    }

    private static func isContent(_ character: Character) -> Bool {
        character != opening && character != closing
    }
}
