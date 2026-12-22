import CryptoKit
import Foundation

// Phase 3a (docs/keeper-ai-design.md §5.2): a passage-level index for Ask's retrieval, in the same
// `transcript-search.sqlite3` as the phrase-search index and built from the same JSON. One row per
// passage: a transcript segment with words, as Today and the daily Markdown show it. `passages` holds
// each passage's recording ID, position, audio offsets, day and start; `passage_fts` holds its words
// under the same row ID; `passage_sources` holds, per recording, the provenance of the transcript the
// rows were made from (its JSON version, source revision and covered span). All three change only
// inside the transactions that already change the words (`save.index.commit`, `rebuild.staging.commit`),
// so a full disk or a kill leaves the old rows or the new ones, never a mix, and adds no write step of
// its own. Retrieval judges privacy by that stored provenance, the version behind the text it returns,
// never by whatever the JSON says later (review round 1, F1).
//
// Only a rebuild writes every transcript's passages, so only a rebuild sets the index's
// `PRAGMA user_version` to `TranscriptIndex.passageGeneration`. A save into an index written before
// phase 3a adds the tables with that one recording's rows and leaves the marker unset, so the upgrade's
// room check still asks for room for the passages it has yet to add (review round 1, F2).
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

    /// The SHA-256 of the transcript JSON the passage was indexed from (`TranscriptSnapshot.version`).
    /// When the JSON on disk has another version, the passage is stale and is not used.
    public let version: String
    /// The transcript's covered span (`Transcript.coveredSpan`) when it was indexed.
    public let span: DateInterval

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
    /// False also when a row was damaged at rest and left out.
    public let complete: Bool
    /// `TranscriptStore.indexGeneration` when read: a caller reading in several steps compares them.
    public let generation: UInt64
}

/// A mention of a name: one passage holding its words in order, or two neighbouring passages of one
/// recording, the first ending with the name's first words and the next starting with the rest.
public struct TranscriptMention: Sendable, Equatable, Hashable {
    public let passages: [TranscriptPassage]
}

/// Mentions read from the index, and whether the index was complete (`TranscriptPassageResults`).
public struct TranscriptMentionResults: Sendable, Equatable {
    public let mentions: [TranscriptMention]
    public let complete: Bool
    public let generation: UInt64
}

/// Counts passage rows a connection could not read back.
final class PassageReadDamage: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var skipped: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    func record() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
}

/// What the passage index records about the transcript a recording's rows were made from.
struct PassageSource: Equatable {
    let version: String
    let revision: String?
    let span: DateInterval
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
    /// `PRAGMA user_version` of an index whose passages a rebuild wrote for every transcript.
    static let passageGeneration: Int64 = 1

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
        try db.execute("""
            CREATE TABLE IF NOT EXISTS passage_sources (
                recording_id TEXT PRIMARY KEY,
                version TEXT NOT NULL,
                revision TEXT,
                span_start TEXT NOT NULL,
                span_end TEXT NOT NULL
            )
            """)
    }

    /// Whether this index has the passage tables.
    func hasPassageTables() throws -> Bool {
        var found = 0
        try db.query("SELECT count(*) FROM sqlite_master WHERE name IN ('passages', 'passage_fts', 'passage_sources')") {
            found = Int(SQLiteDatabase.int64($0, 0))
        }
        return found == 3
    }

    /// Record that a rebuild wrote every transcript's passages, inside the rebuild's transaction.
    func markPassagesComplete() throws {
        try db.execute("PRAGMA user_version = \(Self.passageGeneration)")
    }

    /// Whether a rebuild wrote this index's passages for every transcript (`markPassagesComplete`). A
    /// save into an index from before phase 3a adds the tables but not this.
    func passagesComplete() throws -> Bool {
        var generation: Int64 = 0
        try db.query("PRAGMA user_version") { generation = SQLiteDatabase.int64($0, 0) }
        return try generation == Self.passageGeneration && hasPassageTables()
    }

    /// Replace a recording's passages and their source, inside the caller's transaction. Offsets and
    /// dates are stored as Swift's shortest round-trip text, so they read back exactly.
    func replacePassages(of recordingID: String, with rows: [PassageRow], source: PassageSource) throws {
        try removePassages(of: recordingID)
        // No revision is SQL NULL and any revision, the empty string included, is stored as it is, so the
        // two read back apart: an empty revision is untrusted, no revision is an older transcript (G2).
        let span = [String(source.span.start.timeIntervalSinceReferenceDate), String(source.span.end.timeIntervalSinceReferenceDate)]
        if let revision = source.revision {
            try db.execute("""
                INSERT INTO passage_sources (recording_id, version, revision, span_start, span_end) VALUES (?, ?, ?, ?, ?)
                """, [recordingID, source.version, revision] + span)
        } else {
            try db.execute("""
                INSERT INTO passage_sources (recording_id, version, revision, span_start, span_end) VALUES (?, ?, NULL, ?, ?)
                """, [recordingID, source.version] + span)
        }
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
        try db.execute("DELETE FROM passage_sources WHERE recording_id = ?", [recordingID])
    }

    /// The columns `readPassages` reads, from `passages p`, `passage_fts f` and `passage_sources s`.
    private static let passageColumns = """
        p.recording_id, p.ordinal, p.start_offset, p.end_offset, p.day, p.start_date, f.body, s.version, s.revision,
        s.span_start, s.span_end, s.revision IS NULL
        """

    /// Passages whose words match the FTS5 `match` expression, best first by bm25, then latest day
    /// first, then by row, on days in `days` (inclusive) when given: the `limit` after the first
    /// `offset`. The order is total, so pages read one after another over an unchanged index neither
    /// repeat nor skip a passage. SQLite scores every match for each page either way (bm25 is not an
    /// index), so paging by offset costs no more than paging by the last row's score would, and it
    /// never compares a score that went through text.
    func passages(matching match: String, days: ClosedRange<String>?, offset: Int = 0, limit: Int) throws -> [TranscriptPassage] {
        guard limit > 0, offset >= 0 else { return [] }
        var arguments = [match]
        var dayFilter = ""
        if let days {
            dayFilter = "WHERE p.day >= ? AND p.day <= ?"
            arguments += [days.lowerBound, days.upperBound]
        }
        arguments += [String(limit), String(offset)]
        return try readPassages("""
            SELECT \(Self.passageColumns)
            FROM (SELECT rowid, body, bm25(passage_fts) AS score FROM passage_fts WHERE passage_fts MATCH ?) f
            JOIN passages p ON p.passage_id = f.rowid
            JOIN passage_sources s ON s.recording_id = p.recording_id
            \(dayFilter)
            ORDER BY f.score, p.day DESC, p.passage_id
            LIMIT CAST(? AS INTEGER) OFFSET CAST(? AS INTEGER)
            """, arguments)
    }

    /// A recording's passages with ordinals in `ordinals`, in order.
    func passages(ofRecording recordingID: String, ordinals: ClosedRange<Int>) throws -> [TranscriptPassage] {
        try readPassages("""
            SELECT \(Self.passageColumns)
            FROM passages p
            JOIN passage_fts f ON f.rowid = p.passage_id
            JOIN passage_sources s ON s.recording_id = p.recording_id
            WHERE p.recording_id = ? AND p.ordinal >= CAST(? AS INTEGER) AND p.ordinal <= CAST(? AS INTEGER)
            ORDER BY p.ordinal
            """, [recordingID, String(ordinals.lowerBound), String(ordinals.upperBound)])
    }

    /// Neighbouring passages, as (recording, first ordinal), the first matching `head` and the next
    /// matching `tail` (FTS5 expressions), with either on a day in `days` when given: candidates for a
    /// name split across two passages, which the caller checks word by word. Latest day first, then by
    /// row, a total order: the `limit` after the first `offset`, so the caller pages on past candidates
    /// that fail its check.
    func adjacentPassages(head: String, tail: String, days: ClosedRange<String>?, offset: Int = 0,
                          limit: Int) throws -> [(recordingID: String, ordinal: Int)] {
        guard limit > 0, offset >= 0 else { return [] }
        var arguments = [head, tail]
        var dayFilter = ""
        if let days {
            dayFilter = "AND ((a.day >= ? AND a.day <= ?) OR (b.day >= ? AND b.day <= ?))"
            arguments += [days.lowerBound, days.upperBound, days.lowerBound, days.upperBound]
        }
        arguments += [String(limit), String(offset)]
        var result: [(recordingID: String, ordinal: Int)] = []
        try db.query("""
            SELECT a.recording_id, a.ordinal
            FROM passages a
            JOIN passages b ON b.recording_id = a.recording_id AND b.ordinal = a.ordinal + 1
            WHERE a.passage_id IN (SELECT rowid FROM passage_fts WHERE passage_fts MATCH ?)
              AND b.passage_id IN (SELECT rowid FROM passage_fts WHERE passage_fts MATCH ?)
              \(dayFilter)
            ORDER BY a.day DESC, a.passage_id
            LIMIT CAST(? AS INTEGER) OFFSET CAST(? AS INTEGER)
            """, arguments) { row in
            try Task.checkCancellation()
            result.append((SQLiteDatabase.text(row, 0), Int(SQLiteDatabase.int64(row, 1))))
        }
        return result
    }

    /// Every recording that has passages, for tests.
    func passageRecordingIDs() throws -> Set<String> {
        var result: Set<String> = []
        try db.query("SELECT DISTINCT recording_id FROM passages") { result.insert(SQLiteDatabase.text($0, 0)) }
        return result
    }

    /// Rows of `passageColumns`. A row whose numbers or source do not read back (damaged at rest) is
    /// skipped and counted in `passageDamage`, so the read is reported as not complete (review round 2,
    /// F-b); a span whose length is not finite is damaged too (round 3). A stored empty revision reads
    /// back as the empty string, never as no revision.
    private func readPassages(_ sql: String, _ arguments: [String]) throws -> [TranscriptPassage] {
        var result: [TranscriptPassage] = []
        try db.query(sql, arguments) { row in
            try Task.checkCancellation()
            func number(_ column: Int32) -> Double? { Double(SQLiteDatabase.text(row, column)).flatMap { $0.isFinite ? $0 : nil } }
            let version = SQLiteDatabase.text(row, 7)
            guard let start = number(2), let end = number(3), let date = number(5), let spanStart = number(9),
                  let spanEnd = number(10), spanStart <= spanEnd, (spanEnd - spanStart).isFinite, !version.isEmpty else {
                passageDamage.record()
                return
            }
            let revision: String? = SQLiteDatabase.int64(row, 11) != 0 ? nil : SQLiteDatabase.text(row, 8)
            result.append(TranscriptPassage(
                recordingID: SQLiteDatabase.text(row, 0), ordinal: Int(SQLiteDatabase.int64(row, 1)), startOffset: start,
                endOffset: end, day: SQLiteDatabase.text(row, 4), date: Date(timeIntervalSinceReferenceDate: date),
                text: SQLiteDatabase.text(row, 6), sourceRevision: revision, version: version,
                span: DateInterval(start: Date(timeIntervalSinceReferenceDate: spanStart),
                                   end: Date(timeIntervalSinceReferenceDate: spanEnd))))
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
    /// Candidate pairs for a name split across two passages are read this many at a time at first,
    /// then four times as many up to `maximumMentionPage`.
    static let firstMentionPage = 500
    static let maximumMentionPage = 5_000
    /// Candidate pairs checked for one way of splitting a name before the search stops; the read is
    /// then not complete.
    public static let maximumMentionCandidates = 20_000

    /// What the passage index records about the transcript saved as `data`: the version a snapshot of
    /// that JSON reads as, its source revision and its covered span.
    func passageSource(of transcript: Transcript, savedAs data: Data) -> PassageSource {
        PassageSource(version: Self.version(of: data), revision: transcript.sourceRevision?.revision, span: transcript.coveredSpan)
    }

    /// Words as the passage index's tokenizer (`unicode61 remove_diacritics 2`) splits and folds them:
    /// runs of letters and digits, lowercased, without diacritics.
    static func indexWords(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// The passages a transcript adds to the index: each segment with words, in order, with the day it
    /// starts on, by the same rule as Today (`read`).
    func passageRows(in transcript: Transcript) -> [PassageRow] {
        guard hasCalendarDate(transcript) else { return [] }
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
    /// first, on days in `days` (inclusive `yyyy-MM-dd`) when given: the `limit` after the first `offset`,
    /// so a caller that filters what it reads can page on until it has enough. Read-only, apart from
    /// bringing the projections up to date first as `search` does. At most `maximumPassageTerms` terms
    /// are used.
    public func passages(matchingAny terms: [String], days: ClosedRange<String>? = nil, offset: Int = 0,
                         limit: Int = 50) throws -> TranscriptPassageResults {
        guard limit > 0, offset >= 0, let match = TranscriptIndex.anyOf(Array(terms.prefix(Self.maximumPassageTerms))) else {
            return TranscriptPassageResults(passages: [], complete: true, generation: indexGeneration)
        }
        let read = try readPassageIndex { try $0.passages(matching: match, days: days, offset: offset, limit: limit) }
        return TranscriptPassageResults(passages: read.value, complete: read.complete, generation: read.generation)
    }

    /// Mentions of `name`, at most `limit`: each passage holding its words in order, as phrase search
    /// matches them (best first), then each pair of neighbouring passages of one recording, the first
    /// ending with the name's first words and the next starting with the rest (latest day first). On
    /// days in `days` when given; a pair counts when either passage is. Ask's person scope reads them.
    ///
    /// Candidate pairs are paged until `limit` mentions are found or no candidate is left, so pairs
    /// that only look like a split name never hide a real one. Past `maximumMentionCandidates`
    /// candidates for one split, the search stops and the result is not complete.
    public func mentions(of name: String, days: ClosedRange<String>? = nil, limit: Int = 5_000) throws -> TranscriptMentionResults {
        let words = Self.indexWords(name)
        guard limit > 0, let phrase = TranscriptIndex.anyOf([words.joined(separator: " ")]) else {
            return TranscriptMentionResults(mentions: [], complete: true, generation: indexGeneration)
        }
        var capped = false
        let read = try readPassageIndex { index -> [TranscriptMention] in
            var mentions = try index.passages(matching: phrase, days: days, limit: limit).map { TranscriptMention(passages: [$0]) }
            for split in 1..<max(1, words.count) where mentions.count < limit {
                let head = Array(words[..<split])
                let tail = Array(words[split...])
                guard let headMatch = TranscriptIndex.anyOf([head.joined(separator: " ")]),
                      let tailMatch = TranscriptIndex.anyOf([tail.joined(separator: " ")]) else { continue }
                var offset = 0
                var page = Self.firstMentionPage
                candidates: while mentions.count < limit {
                    guard offset < Self.maximumMentionCandidates else {
                        capped = true
                        break
                    }
                    let requested = min(page, Self.maximumMentionCandidates - offset)
                    let pairs = try index.adjacentPassages(head: headMatch, tail: tailMatch, days: days, offset: offset,
                                                           limit: requested)
                    offset += pairs.count
                    for pair in pairs {
                        try Task.checkCancellation()
                        let rows = try index.passages(ofRecording: pair.recordingID, ordinals: pair.ordinal...(pair.ordinal + 1))
                        // The phrase matches anywhere in a passage; a split name must end the first and start the next.
                        guard rows.count == 2, Array(Self.indexWords(rows[0].text).suffix(head.count)) == head,
                              Array(Self.indexWords(rows[1].text).prefix(tail.count)) == tail else { continue }
                        mentions.append(TranscriptMention(passages: rows))
                        if mentions.count == limit { break candidates }
                    }
                    // Fewer than asked for: no candidate is left.
                    guard pairs.count == requested else { break }
                    page = min(page * 4, Self.maximumMentionPage)
                }
            }
            return mentions
        }
        return TranscriptMentionResults(mentions: read.value, complete: read.complete && !capped, generation: read.generation)
    }

    /// Passages holding `phrase` as consecutive words, as phrase search matches it, best first, on days
    /// in `days` when given. Ask's person scope reads a name's mentions with it.
    public func passages(mentioning phrase: String, days: ClosedRange<String>? = nil,
                         limit: Int = 500) throws -> TranscriptPassageResults {
        guard limit > 0, let match = TranscriptIndex.anyOf([phrase]) else {
            return TranscriptPassageResults(passages: [], complete: true, generation: indexGeneration)
        }
        let read = try readPassageIndex { try $0.passages(matching: match, days: days, limit: limit) }
        return TranscriptPassageResults(passages: read.value, complete: read.complete, generation: read.generation)
    }

    /// A recording's passages with ordinals in `ordinals`, in order: a hit's neighbours.
    public func passages(ofRecording recordingID: String, ordinals: ClosedRange<Int>) throws -> TranscriptPassageResults {
        let read = try readPassageIndex { try $0.passages(ofRecording: recordingID, ordinals: ordinals) }
        return TranscriptPassageResults(passages: read.value, complete: read.complete, generation: read.generation)
    }

    /// Bring the projections up to date as every read does, then read the passage index. With the
    /// projections not current, read the index in place and report it may be incomplete.
    private func readPassageIndex<Value: RangeReplaceableCollection>(
        _ read: (TranscriptIndex) throws -> Value) throws -> (value: Value, complete: Bool, generation: UInt64) {
        try Task.checkCancellation()
        let current = try ensureProjections()
        let index = try TranscriptIndex(url: database, create: false)
        guard try index.hasPassageTables() else { return (Value(), false, indexGeneration) }
        let value = try read(index)
        return (value, current && index.passageDamage.skipped == 0, indexGeneration)
    }

    /// Recordings that have passages in the index, for tests.
    func passageRecordingIDs() throws -> Set<String> {
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        return try index.hasPassageTables() ? index.passageRecordingIDs() : []
    }
}
