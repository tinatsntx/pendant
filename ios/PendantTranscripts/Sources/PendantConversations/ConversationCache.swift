import Foundation
import PendantModels
import PendantTranscripts

/// A topic row: a few words, and the passage where the topic first comes up, so a tap plays from there.
public struct ConversationTopic: Codable, Equatable, Sendable {
    public let title: String
    public let anchor: PassageAnchor

    public init(title: String, anchor: PassageAnchor) {
        self.title = title
        self.anchor = anchor
    }
}

/// What a card says about its conversation.
public struct ConversationNotes: Codable, Equatable, Sendable {
    public let title: String
    public let summary: String
    public let topics: [ConversationTopic]

    public init(title: String, summary: String, topics: [ConversationTopic]) {
        self.title = title
        self.summary = summary
        self.topics = topics
    }
}

/// Who wrote a card's notes.
public enum ConversationEngine: String, Codable, Sendable {
    /// Apple's on-device model.
    case onDeviceModel = "on-device-model"
    /// Keeper's own extractive fallback, when no model is available or the model's answer was unusable.
    case extractive
}

/// One cached conversation, as `conversations.sqlite3` holds it.
public struct StoredConversation: Equatable, Sendable {
    public let id: String
    public let day: String
    public let start: Date
    public let end: Date
    /// The recordings and offsets it draws on.
    public let sources: [ConversationSource]
    public let firstPassage: PassageAnchor
    /// `ConversationSpan.fingerprint` of the passages the notes were written from (design §5.4).
    public let sourceFingerprint: String
    public let isPrivate: Bool
    /// Nil for a Private conversation: nothing is written from its passages.
    public let notes: ConversationNotes?
    /// Nil for a Private conversation.
    public let engine: ConversationEngine?
    /// The writer that made it (`PreparedWriter.key`): the model and prompt version tried, or the
    /// extractive version. A card is rewritten when the writer available changes.
    public let writer: String
    /// `provider/model`, for notes the model wrote; nil otherwise.
    public let modelID: String?
    public let promptVersion: String
    public let generatedAt: Date

    public init(id: String, day: String, start: Date, end: Date, sources: [ConversationSource], firstPassage: PassageAnchor,
                sourceFingerprint: String, isPrivate: Bool, notes: ConversationNotes?, engine: ConversationEngine?,
                writer: String, modelID: String?, promptVersion: String, generatedAt: Date) {
        self.id = id
        self.day = day
        self.start = start
        self.end = end
        self.sources = sources
        self.firstPassage = firstPassage
        self.sourceFingerprint = sourceFingerprint
        self.isPrivate = isPrivate
        self.notes = isPrivate ? nil : notes
        self.engine = isPrivate ? nil : engine
        self.writer = writer
        self.modelID = isPrivate ? nil : modelID
        self.promptVersion = promptVersion
        self.generatedAt = generatedAt
    }
}

/// One whole cached day: every conversation, in order, as the charge run finished it.
public struct StoredDay: Equatable, Sendable {
    public let day: String
    public let timeZone: String
    /// `ConversationFingerprint.day` of the day the conversations were written for.
    public let fingerprint: String
    public let generatedAt: Date
    public let conversations: [StoredConversation]

    public init(day: String, timeZone: String, fingerprint: String, generatedAt: Date, conversations: [StoredConversation]) {
        self.day = day
        self.timeZone = timeZone
        self.fingerprint = fingerprint
        self.generatedAt = generatedAt
        self.conversations = conversations
    }
}

public enum ConversationCacheError: Error, Equatable, Sendable {
    /// The file cannot be opened or written now (locked iPhone, full disk, an I/O error). It is kept and
    /// tried again on a later run.
    case unavailable(String)
    /// A Private mark changed after the write's last check: the write was rolled back, so text written from
    /// passages that may now be Private never reaches the file (`ConversationGenerator`).
    case privacyChanged
}

/// `Assistant Cache/conversations.sqlite3`: the conversation cards, rebuildable from the transcripts at
/// any time (docs/keeper-ai-design.md §5.1). The folder is excluded from the iCloud device backup and,
/// on iOS, uses `completeUnlessOpen` protection like `Transcript Library`.
///
/// Every write survives a full disk or a kill at any step, the same faults the transcript store survives
/// (issue #37, `ConversationCacheFaultTests`):
/// - Each card is stored in one SQLite transaction as soon as it is written (`storeConversation`), so a
///   busy day keeps what each run finished; a card is never half stored. Once every card of a day is
///   written, the day is replaced whole in one transaction (`replaceDay`) and marked whole. A kill leaves a
///   hot journal that SQLite rolls back on the next open.
/// - Reads of a day run in one read transaction, so a write from another connection between them can never
///   pair one version's conversations with another's topics.
/// - Deleted rows are overwritten (`PRAGMA secure_delete`), so the text of a card rewritten after its
///   recording was marked Private does not stay in the file's free pages.
/// - The schema and `PRAGMA user_version` are created in one transaction.
/// - A file of another version, or one that is not a readable database (damaged, truncated, not SQLite),
///   is removed and rebuilt: it is a cache. A file that cannot be opened for now is kept.
/// - Cards are shown only when their source fingerprint matches the transcripts read now
///   (`ConversationCardReader`), so a cache left behind by any fault can never show wrong cards.
///
/// The charge run and the removal at a Private mark (`removeCards(nowPrivateUnder:)`) may use separate
/// instances and connections. SQLite's locks order their transactions, and neither can leave text from a
/// now-Private recording behind: a card or day write checks, inside its transaction and right before its
/// commit, that the Private marks have not changed since the run last checked them (`stillCurrent`, the
/// privacy epoch), and rolls back if they have; the removal takes its write lock before it reads the rows it
/// removes, so it also sees a write that committed after it judged the marks.
public actor ConversationCache {
    public static let folderName = "Assistant Cache"
    public static let fileName = "conversations.sqlite3"
    /// `PRAGMA user_version`. Any other value drops the file and rebuilds it. 2: cards stored one by one,
    /// and the recording-gap rule of fingerprint version 2.
    public static let schemaVersion = 2

    public nonisolated let directory: URL
    public nonisolated let url: URL
    private var database: SQLiteDatabase?
    /// Called before each step that changes a file, with the step's name. Tests inject a full disk or a
    /// kill here (`ConversationCacheFaultTests`). It does nothing in the app.
    private var checkpoint: @Sendable (String) throws -> Void = { _ in }
    /// Tests only: write the open transaction's pages into the file before the commit step, so a kill
    /// there leaves a genuinely hot journal.
    private var spillsBeforeCommit = false
    /// Tests only: called after each read step, to write from another connection between them.
    private var readHook: @Sendable (String) -> Void = { _ in }
    /// Tests only: called as a card or a day write starts, with its commit step's name, before anything is
    /// opened or begun, to change the Private marks and remove cards from another connection right then.
    private var beforeWrite: @Sendable (String) async -> Void = { _ in }

    /// `support` is the app's support folder, the parent of `Transcript Library` and `Assistant Library`.
    public init(support: URL) {
        directory = support.appending(path: Self.folderName, directoryHint: .isDirectory)
        url = directory.appending(path: Self.fileName)
    }

    func setCheckpoint(_ checkpoint: @escaping @Sendable (String) throws -> Void) { self.checkpoint = checkpoint }
    func setSpillsBeforeCommit(_ spills: Bool) { spillsBeforeCommit = spills }
    func setReadHook(_ hook: @escaping @Sendable (String) -> Void) { readHook = hook }
    func setBeforeWrite(_ hook: @escaping @Sendable (String) async -> Void) { beforeWrite = hook }
    /// Tests only: `PRAGMA secure_delete` on the open connection, or nil when none is open.
    func secureDeleteSetting() throws -> Int64? {
        guard let database else { return nil }
        var value: Int64?
        try database.query("PRAGMA secure_delete") { value = SQLiteDatabase.int64($0, 0) }
        return value
    }

    /// Opens the file for a charge run, creating the folder and the file, or rebuilding a file of another
    /// version or one that cannot be read as this cache.
    public func prepare() throws {
        try prepareDirectory()
        _ = try open(create: true)
    }

    /// The whole cached day, or nil when the day is not whole (never finished, or a run is part way through
    /// it), or the file is missing or unreadable. Reading never creates, repairs or removes anything.
    public func day(_ day: String) throws -> StoredDay? {
        guard let db = try open(create: false) else { return nil }
        do {
            return try reading(db) { () -> StoredDay? in
                guard let header = try readHeader(day, in: db), let rows = try readRows(day, in: db),
                      let generated = Self.date(header.generated) else { return nil }
                return StoredDay(day: day, timeZone: header.zone, fingerprint: header.fingerprint, generatedAt: generated,
                                 conversations: rows)
            }
        } catch let failure as SQLiteFailure {
            if failure.meansUnreadableIndex { database = nil }
            return nil
        }
    }

    /// Every card stored for `day`, whether or not the day is whole, in order. Empty when there are none or
    /// the file is missing or unreadable. The read API shows a card only when its fingerprint matches.
    public func conversations(on day: String) throws -> [StoredConversation] {
        try conversations(on: day, readFailureThrows: false)
    }

    /// As `conversations(on:)`, for Today (Phase 2b): a read that fails after the file opened for any reason but
    /// the file being unreadable as this cache (a lock held past the timeout, an I/O error) throws
    /// `ConversationCacheError.unavailable`, so Today falls back to its content from before cards rather than
    /// showing every card as not written. The charge run keeps `conversations(on:)`.
    public func conversationsOrUnavailable(on day: String) throws -> [StoredConversation] {
        try conversations(on: day, readFailureThrows: true)
    }

    private func conversations(on day: String, readFailureThrows: Bool) throws -> [StoredConversation] {
        guard let db = try open(create: false) else { return [] }
        do {
            return try reading(db) { () -> [StoredConversation]? in try readRows(day, in: db) } ?? []
        } catch let failure as SQLiteFailure {
            if failure.meansUnreadableIndex {
                database = nil
                return []
            }
            if readFailureThrows { throw ConversationCacheError.unavailable(failure.detail) }
            return []
        }
    }

    /// Every whole day with cached cards.
    public func days() throws -> Set<String> {
        guard let db = try open(create: false) else { return [] }
        var days: Set<String> = []
        do {
            try db.query("SELECT day FROM days") { days.insert(SQLiteDatabase.text($0, 0)) }
        } catch let failure as SQLiteFailure {
            if failure.meansUnreadableIndex { database = nil }
            return []
        }
        return days
    }

    /// Stores one card in one transaction, replacing the card with its ID. The day is no longer whole until
    /// `replaceDay` finishes it. `stillCurrent` is asked inside the transaction right before the commit; when
    /// it says no, the transaction is rolled back and `ConversationCacheError.privacyChanged` thrown.
    public func storeConversation(_ conversation: StoredConversation, position: Int,
                                  stillCurrent: @escaping @Sendable () -> Bool = { true }) async throws {
        await beforeWrite("cache.conversation.commit")
        let db = try requireOpen()
        try transaction(db, step: "cache.conversation.commit", stillCurrent: stillCurrent) {
            try db.execute("DELETE FROM days WHERE day = ?", [conversation.day])
            try deleteConversation(conversation.id, in: db)
            try insert(conversation, position: position, in: db)
        }
    }

    /// Replaces a day's cards in one transaction and marks the day whole. `stillCurrent` as for
    /// `storeConversation`.
    public func replaceDay(_ stored: StoredDay, stillCurrent: @escaping @Sendable () -> Bool = { true }) async throws {
        await beforeWrite("cache.day.commit")
        let db = try requireOpen()
        try transaction(db, step: "cache.day.commit", stillCurrent: stillCurrent) {
            try deleteDay(stored.day, in: db)
            try db.execute("INSERT INTO days (day, time_zone, fingerprint, generated_at) VALUES (?, ?, ?, ?)",
                           [stored.day, stored.timeZone, stored.fingerprint, Self.text(stored.generatedAt)])
            for (position, conversation) in stored.conversations.enumerated() {
                try insert(conversation, position: position, in: db)
            }
        }
    }

    /// Removes the cards of every day not in `days`, whole or not, in one transaction. Does nothing when none
    /// is stale.
    public func removeDays(notIn keep: Set<String>) throws {
        let db = try requireOpen()
        var stale: [String] = []
        try db.query("SELECT day FROM days UNION SELECT day FROM conversations ORDER BY day") { row in
            let day = SQLiteDatabase.text(row, 0)
            if !keep.contains(day) { stale.append(day) }
        }
        guard !stale.isEmpty else { return }
        try transaction(db, step: "cache.prune.commit") {
            for day in stale { try deleteDay(day, in: db) }
        }
    }

    /// The first step of a day's write (`ConversationGenerator`), in one transaction: removes `ids` (cards of
    /// conversations that no longer exist, and cards holding text from a recording that is now Private) and
    /// stores each Private conversation's card, which has no text. The day is no longer whole until
    /// `replaceDay` finishes it.
    func storePrivate(_ cards: [(position: Int, conversation: StoredConversation)], removing ids: Set<String>,
                      on day: String) async throws {
        await beforeWrite("cache.private.commit")
        let db = try requireOpen()
        try transaction(db, step: "cache.private.commit") {
            try db.execute("DELETE FROM days WHERE day = ?", [day])
            for id in ids.union(cards.map { $0.conversation.id }).sorted() { try deleteConversation(id, in: db) }
            for card in cards { try insert(card.conversation, position: card.position, in: db) }
        }
    }

    /// Removes every cached card that draws on a recording the marks now judge Private, with its day's whole
    /// mark, in one transaction. Keeper calls it as soon as the owner marks a day or a recording Private, so
    /// text written from it does not wait in the file for the next charge run, which may be a locked one that
    /// cannot judge the marks. Marks that cannot judge now (`ConversationPrivacy.isUnknown`) count every
    /// recording as Private without looking any up, so then every card with text goes: it is a cache, and the
    /// next charge run writes the cards again. Keeper refreshes the privacy index first, so that happens only
    /// when the refresh cannot help. A card whose sources do not read back, or name no recording, goes too:
    /// nothing vouches for it. Nothing is created: without a cache file there is nothing to remove.
    ///
    /// The marks are judged on the recordings the cards name, read first. The rows are then read again inside
    /// the write transaction, after its lock is taken, and a card naming a recording that was not judged goes
    /// as well: a card a charge run committed in between (after the run's own last check passed) never stays.
    public func removeCards(nowPrivateUnder marks: any PrivacyMarks) async throws {
        guard let db = try open(create: false) else { return }
        let judged: Set<String>
        do {
            judged = try Self.textCards(in: db).reduce(into: Set<String>()) { $0.formUnion($1.recordings ?? []) }
        } catch let failure as SQLiteFailure {
            if failure.meansUnreadableIndex { database = nil }
            throw ConversationCacheError.unavailable(failure.detail)
        }
        let everything = await ConversationPrivacy.isUnknown(marks)
        var marked: Set<String> = []
        if !everything && !judged.isEmpty { marked = await marks.privateRecordings(among: judged) }
        // The marks were awaited: take the connection again, as it may have been dropped meanwhile.
        guard let current = try open(create: false) else { return }
        try transaction(current, step: "cache.purge.commit") {
            let gone = try Self.textCards(in: current).filter { card in
                guard let recordings = card.recordings else { return true }
                return everything || !recordings.isSubset(of: judged) || !recordings.isDisjoint(with: marked)
            }
            for day in Set(gone.map(\.day)).sorted() { try current.execute("DELETE FROM days WHERE day = ?", [day]) }
            for card in gone { try deleteConversation(card.id, in: current) }
        }
    }

    /// Every card with text, with the recordings its sources name: nil when they do not read back or name none.
    private static func textCards(in db: SQLiteDatabase) throws -> [(id: String, day: String, recordings: Set<String>?)] {
        var cards: [(id: String, day: String, recordings: Set<String>?)] = []
        try db.query("SELECT id, day, sources FROM conversations WHERE is_private = 0") { row in
            let sources = try? JSONDecoder().decode([ConversationSource].self, from: Data(SQLiteDatabase.text(row, 2).utf8))
            let recordings = sources.map { Set($0.map(\.recordingID)) }
            cards.append((SQLiteDatabase.text(row, 0), SQLiteDatabase.text(row, 1), recordings?.isEmpty == false ? recordings : nil))
        }
        return cards
    }

    // MARK: Opening

    private func prepareDirectory() throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if !manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            try checkpoint("cache.directory.create")
            #if os(iOS)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
            #else
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            #endif
        } else if !isDirectory.boolValue {
            throw CocoaError(.fileWriteFileExists)
        }
        // Rebuildable, so never in the iCloud device backup (design §5.1, owner decision 2).
        var folder = directory
        folder.removeAllCachedResourceValues()
        if (try? folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) != true {
            try checkpoint("cache.directory.exclude")
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
    }

    private func requireOpen() throws -> SQLiteDatabase {
        guard let db = try open(create: true) else { throw ConversationCacheError.unavailable("The cache could not be opened.") }
        return db
    }

    /// The open, checked database. With `create` false, nil when the file is missing, of another version or
    /// unreadable, and nothing is written. With `create` true, such a file is rebuilt.
    private func open(create: Bool) throws -> SQLiteDatabase? {
        if let database { return database }
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard create || exists else { return nil }
        if create && !exists { try checkpoint("cache.create") }
        var opened: SQLiteDatabase?
        do {
            opened = try SQLiteDatabase(url: url, create: create)
        } catch let failure as SQLiteFailure where failure.meansUnreadableIndex {
            guard create else { return nil }
            return try rebuild()
        } catch let failure as SQLiteFailure {
            throw ConversationCacheError.unavailable(failure.detail)
        }
        guard let state = try opened.map({ try check($0) }) else { return nil }
        switch state {
        case .current:
            guard let db = opened else { return nil }
            try configure(db)
            database = db
            return db
        case .empty:
            guard create, let db = opened else { return nil }
            try configure(db)
            try createSchema(db)
            database = db
            return db
        case .unusable:
            guard create else { return nil }
            // Close this connection before the file is removed and made again.
            opened = nil
            return try rebuild()
        }
    }

    private enum FileState { case current, empty, unusable }

    /// Whether the file is this cache at this version, a new empty database, or anything else.
    private func check(_ db: SQLiteDatabase) throws -> FileState {
        do {
            var version: Int64 = -1
            try db.query("PRAGMA user_version") { version = SQLiteDatabase.int64($0, 0) }
            var tables: Set<String> = []
            try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert(SQLiteDatabase.text($0, 0)) }
            if version == 0 && tables.isEmpty { return .empty }
            guard version == Int64(Self.schemaVersion), tables.isSuperset(of: ["days", "conversations", "topics"]) else {
                return .unusable
            }
            var result = ""
            try db.query("PRAGMA quick_check") { if result.isEmpty { result = SQLiteDatabase.text($0, 0) } }
            return result == "ok" ? .current : .unusable
        } catch let failure as SQLiteFailure where failure.meansUnreadableIndex {
            return .unusable
        } catch let failure as SQLiteFailure {
            throw ConversationCacheError.unavailable(failure.detail)
        }
    }

    /// Removes the file and its journal, then creates it again. The journal goes first: a journal left
    /// beside a new database would be played into it.
    private func rebuild() throws -> SQLiteDatabase {
        database = nil
        let folder = url.deletingLastPathComponent()
        for suffix in ["-journal", "-wal", "-shm", ""] {
            let file = folder.appending(path: Self.fileName + suffix)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            try checkpoint(suffix.isEmpty ? "cache.reset.remove" : "cache.reset.journal.remove")
            try FileManager.default.removeItem(at: file)
        }
        try checkpoint("cache.create")
        let db: SQLiteDatabase
        do {
            db = try SQLiteDatabase(url: url, create: true)
        } catch let failure as SQLiteFailure {
            throw ConversationCacheError.unavailable(failure.detail)
        }
        try configure(db)
        try createSchema(db)
        database = db
        return db
    }

    /// Every connection kept overwrites what it deletes, so a card's text is gone from the file once its row
    /// is (a recording marked Private later, a re-transcription).
    private func configure(_ db: SQLiteDatabase) throws {
        do {
            try db.execute("PRAGMA secure_delete = ON")
        } catch let failure as SQLiteFailure {
            throw ConversationCacheError.unavailable(failure.detail)
        }
    }

    private func createSchema(_ db: SQLiteDatabase) throws {
        try transaction(db, step: "cache.schema.commit") {
            try db.execute("""
                CREATE TABLE days (
                    day TEXT PRIMARY KEY NOT NULL,
                    time_zone TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    generated_at TEXT NOT NULL
                )
                """)
            try db.execute("""
                CREATE TABLE conversations (
                    id TEXT PRIMARY KEY NOT NULL,
                    day TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    start_time TEXT NOT NULL,
                    end_time TEXT NOT NULL,
                    sources TEXT NOT NULL,
                    first_recording TEXT NOT NULL,
                    first_offset TEXT NOT NULL,
                    source_fingerprint TEXT NOT NULL,
                    is_private INTEGER NOT NULL,
                    title TEXT,
                    summary TEXT,
                    engine TEXT,
                    writer TEXT NOT NULL,
                    model_id TEXT,
                    prompt_version TEXT NOT NULL,
                    generated_at TEXT NOT NULL
                )
                """)
            try db.execute("CREATE INDEX conversations_by_day ON conversations (day, position)")
            try db.execute("""
                CREATE TABLE topics (
                    conversation_id TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    recording_id TEXT NOT NULL,
                    start_offset TEXT NOT NULL,
                    PRIMARY KEY (conversation_id, position)
                )
                """)
            try db.execute("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    // MARK: Writing

    /// Runs `body` in one transaction, then the commit step. Any failure rolls the transaction back, so the
    /// file keeps exactly what it held before. `stillCurrent` is asked last, right before the commit, with
    /// the write lock held: no means `ConversationCacheError.privacyChanged`, rolled back.
    private func transaction(_ db: SQLiteDatabase, step: String, stillCurrent: () -> Bool = { true },
                             _ body: () throws -> Void) throws {
        do {
            try db.execute("BEGIN IMMEDIATE")
        } catch let failure as SQLiteFailure {
            if failure.meansUnreadableIndex { database = nil }
            throw ConversationCacheError.unavailable(failure.detail)
        }
        do {
            try body()
            if spillsBeforeCommit { try db.flushCache() }
            try checkpoint(step)
            guard stillCurrent() else { throw ConversationCacheError.privacyChanged }
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            if let failure = error as? SQLiteFailure {
                if failure.meansUnreadableIndex { database = nil }
                throw ConversationCacheError.unavailable(failure.detail)
            }
            throw error
        }
    }

    private func deleteDay(_ day: String, in db: SQLiteDatabase) throws {
        try db.execute("DELETE FROM topics WHERE conversation_id IN (SELECT id FROM conversations WHERE day = ?)", [day])
        try db.execute("DELETE FROM conversations WHERE day = ?", [day])
        try db.execute("DELETE FROM days WHERE day = ?", [day])
    }

    private func deleteConversation(_ id: String, in db: SQLiteDatabase) throws {
        try db.execute("DELETE FROM topics WHERE conversation_id = ?", [id])
        try db.execute("DELETE FROM conversations WHERE id = ?", [id])
    }

    private func insert(_ conversation: StoredConversation, position: Int, in db: SQLiteDatabase) throws {
        let sources = String(decoding: try JSONEncoder().encode(conversation.sources), as: UTF8.self)
        try db.execute("""
            INSERT INTO conversations (id, day, position, start_time, end_time, sources, first_recording, first_offset,
                source_fingerprint, is_private, title, summary, engine, writer, model_id, prompt_version, generated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [conversation.id, conversation.day, String(position), Self.text(conversation.start), Self.text(conversation.end),
                  sources, conversation.firstPassage.recordingID, String(conversation.firstPassage.offset),
                  conversation.sourceFingerprint, conversation.isPrivate ? "1" : "0",
                  conversation.notes?.title ?? "", conversation.notes?.summary ?? "", conversation.engine?.rawValue ?? "",
                  conversation.writer, conversation.modelID ?? "", conversation.promptVersion, Self.text(conversation.generatedAt)])
        for (index, topic) in (conversation.notes?.topics ?? []).enumerated() {
            try db.execute("""
                INSERT INTO topics (conversation_id, position, title, recording_id, start_offset) VALUES (?, ?, ?, ?, ?)
                """, [conversation.id, String(index), topic.title, topic.anchor.recordingID, String(topic.anchor.offset)])
        }
    }

    // MARK: Reading

    /// Runs `body`'s reads in one read transaction, so they all see the file as of one commit.
    private func reading<T>(_ db: SQLiteDatabase, _ body: () throws -> T) throws -> T {
        try db.execute("BEGIN")
        do {
            let result = try body()
            try db.execute("COMMIT")
            return result
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    private struct Header {
        let zone: String
        let fingerprint: String
        let generated: String
    }

    private func readHeader(_ day: String, in db: SQLiteDatabase) throws -> Header? {
        var header: Header?
        try db.query("SELECT time_zone, fingerprint, generated_at FROM days WHERE day = ?", [day]) { row in
            header = Header(zone: SQLiteDatabase.text(row, 0), fingerprint: SQLiteDatabase.text(row, 1),
                            generated: SQLiteDatabase.text(row, 2))
        }
        readHook("read.days")
        return header
    }

    /// The day's cards in order, or nil when a row does not read back: that counts as no cache for the day,
    /// so its cards are written again.
    private func readRows(_ day: String, in db: SQLiteDatabase) throws -> [StoredConversation]? {
        var topics: [String: [ConversationTopic]] = [:]
        var malformed = false
        try db.query("""
            SELECT t.conversation_id, t.title, t.recording_id, t.start_offset FROM topics t
            JOIN conversations c ON c.id = t.conversation_id WHERE c.day = ? ORDER BY t.conversation_id, t.position
            """, [day]) { row in
            guard let offset = Double(SQLiteDatabase.text(row, 3)) else { malformed = true; return }
            topics[SQLiteDatabase.text(row, 0), default: []].append(
                ConversationTopic(title: SQLiteDatabase.text(row, 1),
                                  anchor: PassageAnchor(recordingID: SQLiteDatabase.text(row, 2), offset: offset)))
        }
        readHook("read.topics")
        var conversations: [StoredConversation] = []
        try db.query("""
            SELECT id, start_time, end_time, sources, first_recording, first_offset, source_fingerprint, is_private,
                title, summary, engine, writer, model_id, prompt_version, generated_at
            FROM conversations WHERE day = ? ORDER BY position, start_time, id
            """, [day]) { row in
            let text = { (column: Int32) in SQLiteDatabase.text(row, column) }
            guard let start = Self.date(text(1)), let end = Self.date(text(2)), let offset = Double(text(5)),
                  let sources = try? JSONDecoder().decode([ConversationSource].self, from: Data(text(3).utf8)),
                  let generated = Self.date(text(14)) else { malformed = true; return }
            let id = text(0)
            let isPrivate = text(7) == "1"
            var engine: ConversationEngine?
            if !isPrivate {
                guard let parsed = ConversationEngine(rawValue: text(10)) else { malformed = true; return }
                engine = parsed
            }
            let model = text(12)
            conversations.append(StoredConversation(
                id: id, day: day, start: start, end: end, sources: sources,
                firstPassage: PassageAnchor(recordingID: text(4), offset: offset), sourceFingerprint: text(6),
                isPrivate: isPrivate,
                notes: isPrivate ? nil : ConversationNotes(title: text(8), summary: text(9), topics: topics[id] ?? []),
                engine: engine, writer: text(11), modelID: model.isEmpty ? nil : model, promptVersion: text(13),
                generatedAt: generated))
        }
        readHook("read.conversations")
        return malformed ? nil : conversations
    }

    /// Seconds since the reference date, written so they read back exactly.
    private static func text(_ date: Date) -> String { String(date.timeIntervalSinceReferenceDate) }

    private static func date(_ text: String) -> Date? {
        Double(text).map { Date(timeIntervalSinceReferenceDate: $0) }
    }
}
