#if canImport(SQLite3)
import Foundation
import PendantAssistant
import PendantModels
import SQLite3

/// Why the Ask history could not be read or written.
public enum AssistantStoreError: Error, Sendable, Equatable, LocalizedError {
    /// The disk is full: nothing was written, and everything stored before is kept.
    case full
    /// The file can't be opened or written now (the iPhone is locked, an I/O error). It is kept.
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .full: "This iPhone is out of space, so it wasn't saved. Everything saved before is kept."
        case .unavailable(let reason): reason
        }
    }
}

/// `Assistant Library/assistant.sqlite3` (docs/keeper-ai-design.md §5.1, §5.3): Ask's chats, questions,
/// answers and citations, starred passages, and from version 2 the to-dos and their lists
/// (`AssistantStore+Todos.swift`). It is the owner's own history, not a cache: it is
/// never rebuilt or dropped, and it is in the iCloud device backup (decision 2), like the rest of
/// `Assistant Library`. On iOS its files use `completeUnlessOpen` protection.
///
/// - **Atomic writes.** Each write is one SQLite transaction with a rollback journal: a question (with its
///   new chat), an answer with its citations (replacing an earlier answer to the same question), a chat
///   deletion with all its messages and citations, a star, an unstar. A full disk or a kill at any step
///   leaves exactly what was committed before; a kill leaves a hot journal that SQLite rolls back on the
///   next open (`AssistantStoreFaultTests`).
/// - **Schema.** `PRAGMA user_version`, with numbered, forward-only migrations from an empty file, each
///   in one transaction. Version 1 is the first; version 2 adds the to-do tables to a version 1 file; version 3
///   adds the recap tables (`AssistantStore+Recaps.swift`).
/// - **Never deleted.** A file that is not a database, is damaged, or comes from a newer version is set
///   aside under a new name beside it, with its journal, and reported (`setAside`); a new store is started.
///   A file that can't be opened for now is kept and tried again.
/// - **Contained.** `Assistant Library` must be a real folder in the support folder and the file a regular
///   file with one link; SQLite opens it without following links.
/// - **Deleted text is overwritten** (`PRAGMA secure_delete`), so a deleted chat's text does not stay in
///   the file's free pages.
public actor AssistantStore: AskHistoryStore {
    public static let fileName = "assistant.sqlite3"
    /// `PRAGMA user_version` this build writes. Version 2 (phase 4a-1) adds the to-dos; version 3 (phase 4b-1) the
    /// recap schedules and their history.
    public static let schemaVersion = 3

    public nonisolated let directory: URL
    public nonisolated let url: URL
    private let support: URL
    private var database: StoreDatabase?
    /// Files set aside since this store opened, by name.
    public private(set) var setAside: [String] = []

    /// Called before each step that changes a file, with the step's name. Tests inject a full disk or a
    /// kill here (`AssistantStoreFaultTests`). It does nothing in the app.
    private var checkpoint: @Sendable (String) throws -> Void = { _ in }
    /// Tests only: a SQLite failure with this result code from the first read of the file's state when it
    /// opens, as a locked iPhone's protected file gives (`AssistantStoreLockedTests`).
    private var stateReadFailure: Int32?
    /// Tests only: write the open transaction's pages into the file before the commit step, so a kill
    /// there leaves a hot journal.
    private var spillsBeforeCommit = false
    /// Tests only: every ROLLBACK fails, as one can on a damaged file or a failing disk.
    private var failsRollback = false
    private let now: @Sendable () -> Date

    /// `support` is the app's support folder, the parent of `Assistant Library`.
    public init(support: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.support = support
        directory = support.appending(path: AssistantLibrary.folderName, directoryHint: .isDirectory)
        url = directory.appending(path: Self.fileName)
        self.now = now
    }

    func setCheckpoint(_ checkpoint: @escaping @Sendable (String) throws -> Void) { self.checkpoint = checkpoint }
    func setSpillsBeforeCommit(_ spills: Bool) { spillsBeforeCommit = spills }
    func setFailsRollback(_ fails: Bool) { failsRollback = fails }
    func setStateReadFailure(_ code: Int32?) { stateReadFailure = code }
    /// Tests only: closes the connection, as a relaunch would.
    func close() { database = nil }
    /// Tests only: runs SQL on the open file.
    func executeForTests(_ sql: String) throws { try requireOpen().execute(sql) }

    /// Opens the store now, so a screen can say when it can't be read.
    public func open() throws { _ = try requireOpen() }

    // MARK: Reading

    public func chats() throws -> [AskChat] {
        let db = try requireOpen()
        var chats: [AskChat] = []
        try read(db) {
            try db.query("SELECT id, title, created, updated FROM chats ORDER BY updated DESC, created DESC, id") { row in
                chats.append(AskChat(id: row.text(0), title: row.text(1), created: Date(timeIntervalSinceReferenceDate: row.real(2)),
                                     updated: Date(timeIntervalSinceReferenceDate: row.real(3))))
            }
        }
        return chats
    }

    public func turns(inChat chatID: String) throws -> [AskTurn] {
        let db = try requireOpen()
        var turns: [AskTurn] = []
        try read(db) { turns = try readTurns(db, where: "chat_id = ?", [.text(chatID)]) }
        return turns
    }

    public func turn(_ id: String) throws -> AskTurn? {
        let db = try requireOpen()
        var turns: [AskTurn] = []
        try read(db) { turns = try readTurns(db, where: "id = ?", [.text(id)]) }
        return turns.first
    }

    public func stars() throws -> [StarredPassage] {
        let db = try requireOpen()
        var stars: [StarredPassage] = []
        try read(db) {
            try db.query("""
                SELECT recording_id, start_offset, end_offset, ordinal, passage_hash, passage_date, created FROM stars
                ORDER BY created DESC, recording_id, start_offset
                """) { row in
                stars.append(StarredPassage(recordingID: row.text(0), offset: row.real(1), endOffset: row.real(2),
                                            ordinal: Int(row.integer(3)), passageHash: row.text(4),
                                            date: Date(timeIntervalSinceReferenceDate: row.real(5)),
                                            created: Date(timeIntervalSinceReferenceDate: row.real(6))))
            }
        }
        return stars
    }

    /// Questions matching `condition`, in chat order, each with its answer and citations, read in one
    /// read transaction by the caller.
    private func readTurns(_ db: StoreDatabase, where condition: String, _ arguments: [StoreValue]) throws -> [AskTurn] {
        var turns: [AskTurn] = []
        try db.query("""
            SELECT id, chat_id, position, text, scope, search_text, created FROM messages
            WHERE role = 'question' AND \(condition) ORDER BY chat_id, position
            """, arguments) { row in
            let scope = (try? Self.decoder.decode(AskScope.self, from: Data(row.text(4).utf8))) ?? AskScope()
            turns.append(AskTurn(id: row.text(0), chatID: row.text(1), position: Int(row.integer(2)), question: row.text(3),
                                 scope: scope, searchText: row.optionalText(5),
                                 asked: Date(timeIntervalSinceReferenceDate: row.real(6))))
        }
        for index in turns.indices {
            turns[index].answer = try readAnswer(db, question: turns[index].id)
        }
        return turns
    }

    private func readAnswer(_ db: StoreDatabase, question: String) throws -> AskAnswer? {
        var answer: AskAnswer?
        try db.query("""
            SELECT id, text, kind, state, notices, destination, sources, results, created, provenance FROM messages
            WHERE role = 'answer' AND question_id = ?
            """, [.text(question)]) { row in
            func decode<T: Decodable>(_ type: T.Type, _ column: Int32) throws -> T {
                try Self.decoder.decode(type, from: Data(row.text(column).utf8))
            }
            answer = AskAnswer(id: row.text(0), text: row.text(1), kind: try decode(AskAnswerKind.self, 2),
                               state: try decode(AskAnswerState.self, 3), notices: try decode([AskNotice].self, 4),
                               destination: try row.optionalText(5).map { try Self.decoder.decode(AskDestination.self, from: Data($0.utf8)) },
                               sources: Set(try decode([String].self, 6)),
                               provenance: try decode([String: [AskSourceProvenance]].self, 9),
                               results: try decode([AskSearchResult].self, 7),
                               answered: Date(timeIntervalSinceReferenceDate: row.real(8)))
        }
        guard var found = answer else { return nil }
        try db.query("""
            SELECT number, recording_id, ordinal, start_offset, end_offset, passage_date, quote, passage_hash,
                   recording_revision, source_version
            FROM citations WHERE message_id = ? ORDER BY position
            """, [.text(found.id)]) { row in
            found.citations.append(AskCitation(number: Int(row.integer(0)), recordingID: row.text(1), ordinal: Int(row.integer(2)),
                                               startOffset: row.real(3), endOffset: row.real(4),
                                               date: Date(timeIntervalSinceReferenceDate: row.real(5)), quote: row.text(6),
                                               passageHash: row.text(7), recordingRevision: row.optionalText(8),
                                               sourceVersion: row.text(9)))
        }
        return found
    }

    // MARK: Writing

    @discardableResult
    public func addQuestion(_ turn: AskTurn, newChat: AskChat?) throws -> AskTurn {
        let db = try requireOpen()
        let scope = try Self.json(turn.scope)
        var stored = turn
        stored.answer = nil
        try transaction(db, step: "assistant.question.commit") {
            if let newChat {
                try db.execute("INSERT INTO chats (id, title, created, updated) VALUES (?, ?, ?, ?)",
                               [.text(newChat.id), .text(newChat.title), .real(newChat.created.timeIntervalSinceReferenceDate),
                                .real(newChat.updated.timeIntervalSinceReferenceDate)])
            } else {
                guard try exists(db, "SELECT 1 FROM chats WHERE id = ?", [.text(turn.chatID)]) else {
                    throw AskHistoryNotFound(id: turn.chatID)
                }
                try db.execute("UPDATE chats SET updated = ? WHERE id = ?",
                               [.real(turn.asked.timeIntervalSinceReferenceDate), .text(turn.chatID)])
            }
            // The next position in the chat, read in the question's own write transaction, so two questions
            // asked at once never share one (codex review of PR #58, P2). A unique index backs it.
            var next: Int64 = 0
            try db.query("SELECT coalesce(max(position) + 1, 0) FROM messages WHERE chat_id = ? AND role = 'question'",
                         [.text(turn.chatID)]) { next = $0.integer(0) }
            stored.position = Int(next)
            try db.execute("""
                INSERT INTO messages (id, chat_id, position, role, question_id, text, scope, search_text, created)
                VALUES (?, ?, ?, 'question', NULL, ?, ?, ?, ?)
                """, [.text(turn.id), .text(turn.chatID), .integer(next), .text(turn.question), .text(scope),
                      .optional(turn.searchText), .real(turn.asked.timeIntervalSinceReferenceDate)])
        }
        return stored
    }

    public func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) throws {
        let db = try requireOpen()
        let kind = try Self.json(answer.kind)
        let state = try Self.json(answer.state)
        let notices = try Self.json(answer.notices)
        let destination = try answer.destination.map { try Self.json($0) }
        let sources = try Self.json(answer.sources.sorted())
        let provenance = try Self.json(answer.provenance)
        let results = try Self.json(answer.results)
        try transaction(db, step: "assistant.answer.commit") {
            var question: (chat: String, position: Int64)?
            try db.query("SELECT chat_id, position FROM messages WHERE id = ? AND role = 'question'", [.text(turnID)]) { row in
                question = (row.text(0), row.integer(1))
            }
            guard let question else { throw AskHistoryNotFound(id: turnID) }
            // Retry: the earlier answer and its citations go in the same transaction as the new one.
            try db.execute("""
                DELETE FROM citations WHERE message_id IN (SELECT id FROM messages WHERE role = 'answer' AND question_id = ?)
                """, [.text(turnID)])
            try db.execute("DELETE FROM messages WHERE role = 'answer' AND question_id = ?", [.text(turnID)])
            try db.execute("""
                INSERT INTO messages (id, chat_id, position, role, question_id, text, kind, state, notices, destination,
                                      sources, provenance, results, created)
                VALUES (?, ?, ?, 'answer', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(answer.id), .text(question.chat), .integer(question.position), .text(turnID), .text(answer.text),
                      .text(kind), .text(state), .text(notices), .optional(destination), .text(sources), .text(provenance),
                      .text(results), .real(answer.answered.timeIntervalSinceReferenceDate)])
            for (position, citation) in answer.citations.enumerated() {
                try db.execute("""
                    INSERT INTO citations (message_id, position, number, recording_id, ordinal, start_offset, end_offset,
                                           passage_date, quote, passage_hash, recording_revision, source_version)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.text(answer.id), .integer(Int64(position)), .integer(Int64(citation.number)), .text(citation.recordingID),
                          .integer(Int64(citation.ordinal)), .real(citation.startOffset), .real(citation.endOffset),
                          .real(citation.date.timeIntervalSinceReferenceDate), .text(citation.quote), .text(citation.passageHash),
                          .optional(citation.recordingRevision), .text(citation.sourceVersion)])
            }
            try db.execute("UPDATE chats SET updated = max(updated, ?) WHERE id = ?",
                           [.real(answer.answered.timeIntervalSinceReferenceDate), .text(question.chat)])
        }
    }

    public func deleteChat(_ chatID: String) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.chat.delete.commit") {
            try db.execute("DELETE FROM citations WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)", [.text(chatID)])
            try db.execute("DELETE FROM messages WHERE chat_id = ?", [.text(chatID)])
            try db.execute("DELETE FROM chats WHERE id = ?", [.text(chatID)])
        }
    }

    public func star(_ star: StarredPassage) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.star.commit") {
            try db.execute("""
                INSERT OR REPLACE INTO stars (recording_id, start_offset, end_offset, ordinal, passage_hash, passage_date, created)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, [.text(star.recordingID), .real(star.offset), .real(star.endOffset), .integer(Int64(star.ordinal)),
                      .text(star.passageHash), .real(star.date.timeIntervalSinceReferenceDate),
                      .real(star.created.timeIntervalSinceReferenceDate)])
        }
    }

    public func toggleStar(_ star: StarredPassage) throws -> Bool {
        let db = try requireOpen()
        var starred = false
        // Read and flip in one write transaction (review round 2 of PR #60, H3).
        try transaction(db, step: "assistant.star.toggle.commit") {
            var stored = false
            try db.query("SELECT 1 FROM stars WHERE recording_id = ? AND start_offset = ?",
                         [.text(star.recordingID), .real(star.offset)]) { _ in stored = true }
            if stored {
                try db.execute("DELETE FROM stars WHERE recording_id = ? AND start_offset = ?",
                               [.text(star.recordingID), .real(star.offset)])
            } else {
                try db.execute("""
                    INSERT INTO stars (recording_id, start_offset, end_offset, ordinal, passage_hash, passage_date, created)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, [.text(star.recordingID), .real(star.offset), .real(star.endOffset), .integer(Int64(star.ordinal)),
                          .text(star.passageHash), .real(star.date.timeIntervalSinceReferenceDate),
                          .real(star.created.timeIntervalSinceReferenceDate)])
            }
            starred = !stored
        }
        return starred
    }

    public func unstar(recordingID: String, offset: TimeInterval) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.unstar.commit") {
            try db.execute("DELETE FROM stars WHERE recording_id = ? AND start_offset = ?", [.text(recordingID), .real(offset)])
        }
    }

    // MARK: Transactions

    /// Runs `body` in one write transaction, then the commit step. Any failure rolls it back, so the file
    /// keeps exactly what it held before.
    /// `stillCurrent` is asked last, right before `COMMIT`, with the write lock held: no rolls the write back
    /// and throws `TodoPrivacyChanged` (the privacy epoch moved, as for conversation cards).
    func transaction(_ db: StoreDatabase, step: String, stillCurrent: () -> Bool = { true }, _ body: () throws -> Void) throws {
        do {
            try db.execute("BEGIN IMMEDIATE")
        } catch {
            throw mapped(error)
        }
        do {
            try body()
            if spillsBeforeCommit { try db.flushCache() }
            try checkpoint(step)
            guard stillCurrent() else { throw TodoPrivacyChanged() }
            try db.execute("COMMIT")
        } catch {
            rollBack(db)
            throw mapped(error)
        }
    }

    /// Reads in one read transaction, so a write from another connection can't come between its reads.
    func read(_ db: StoreDatabase, _ body: () throws -> Void) throws {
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

    /// Ends a failed transaction. A ROLLBACK that fails, or leaves the connection inside a transaction,
    /// drops the connection: closing it rolls back what was left, and the next call opens the file again,
    /// so no later write runs inside the failed one's transaction (review round 1 of PR #58, B3).
    private func rollBack(_ db: StoreDatabase) {
        let rolledBack = !failsRollback && (try? db.execute("ROLLBACK")) != nil
        if !rolledBack || !db.isAutocommit { database = nil }
    }

    func exists(_ db: StoreDatabase, _ sql: String, _ arguments: [StoreValue]) throws -> Bool {
        var found = false
        try db.query(sql, arguments) { _ in found = true }
        return found
    }

    /// A full disk as `.full`; another SQLite failure as `.unavailable`; anything else as it is.
    private func mapped(_ error: any Error) -> any Error {
        if let failure = error as? StoreSQLiteFailure {
            if failure.meansDamaged { database = nil }
            return failure.meansFull ? AssistantStoreError.full : AssistantStoreError.unavailable(failure.detail)
        }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return AssistantStoreError.full }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return AssistantStoreError.full }
        return error
    }

    static var decoder: JSONDecoder { JSONDecoder() }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: Opening

    func requireOpen() throws -> StoreDatabase {
        if let database { return database }
        do {
            return try openStore()
        } catch {
            database = nil
            throw mapped(error)
        }
    }

    private func openStore() throws -> StoreDatabase {
        let folder = try prepareDirectory()
        let file = folder.appending(path: Self.fileName)
        try checkFile(file)
        let exists = FileManager.default.fileExists(atPath: file.path)
        if !exists { try checkpoint("assistant.create") }
        var opened: StoreDatabase? = try StoreDatabase(url: file, create: true)
        switch try state(of: opened!) {
        case .current:
            break
        case .empty:
            try migrate(opened!, from: 0)
        case .older(let version):
            try migrate(opened!, from: version)
        case .unusable:
            // Close this connection before the file is moved aside and a new one made.
            opened = nil
            try setFileAside(file, in: folder)
            try checkpoint("assistant.create")
            opened = try StoreDatabase(url: file, create: true)
            guard case .empty = try state(of: opened!) else {
                throw AssistantStoreError.unavailable("The Ask history could not be started again.")
            }
            try migrate(opened!, from: 0)
        }
        let db = opened!
        try db.execute("PRAGMA secure_delete = ON")
        database = db
        return db
    }

    /// `Assistant Library` inside the support folder, created with its protection class when missing, at
    /// the support folder's real path (`realpath`, every link resolved), so SQLite can open the file with
    /// `SQLITE_OPEN_NOFOLLOW`: a link anywhere in that path was put there since, and the open fails. The
    /// folder must be a real folder, never a link.
    private func prepareDirectory() throws -> URL {
        let files = FileManager.default
        if !files.fileExists(atPath: support.path) {
            try files.createDirectory(at: support, withIntermediateDirectories: true)
        }
        guard let real = realpath(support.path, nil) else {
            throw AssistantStoreError.unavailable("Keeper's support folder could not be opened.")
        }
        let container = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        let folder = container.appending(path: AssistantLibrary.folderName, directoryHint: .isDirectory)
        if let attributes = try? files.attributesOfItem(atPath: folder.path) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw AssistantStoreError.unavailable("\(AssistantLibrary.folderName) is not a folder inside Keeper's support folder.")
            }
            return folder
        }
        try checkpoint("assistant.directory.create")
        #if os(iOS)
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        #else
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        #endif
        return folder
    }

    /// The file, when it exists, must be a regular file with one link.
    private func checkFile(_ file: URL) throws {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return }
        let links = (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1
        guard attributes[.type] as? FileAttributeType == .typeRegular, links == 1 else {
            throw AssistantStoreError.unavailable("The Ask history is not a regular file, so Keeper won't open it.")
        }
    }

    enum FileState: Equatable { case current, empty, older(Int), unusable }

    /// What the file is. Only a file SQLite reports as not a database or damaged (NOTADB, CORRUPT), or one
    /// that reads as another version or fails `quick_check`, is unusable and set aside. Any other failure (a
    /// locked iPhone's protected file: CANTOPEN, IOERR, AUTH, PERM; a lock held past the timeout) is thrown,
    /// so the file is kept and the store reads as unavailable, to be tried again (`classify`).
    private func state(of db: StoreDatabase) throws -> FileState {
        do {
            if let stateReadFailure { throw StoreSQLiteFailure(detail: "Injected state read failure.", code: stateReadFailure) }
            var version: Int64 = -1
            try db.query("PRAGMA user_version") { version = $0.integer(0) }
            var tables: Set<String> = []
            try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert($0.text(0)) }
            let verdict = Self.verdict(version: version, tables: tables)
            switch verdict {
            case .empty, .unusable: return verdict
            case .current, .older: break
            }
            var check = ""
            try db.query("PRAGMA quick_check") { if check.isEmpty { check = $0.text(0) } }
            guard check == "ok" else { return .unusable }
            return verdict
        } catch let failure as StoreSQLiteFailure {
            guard let verdict = Self.classify(failure) else { throw failure }
            return verdict
        }
    }

    /// The file state a SQLite failure while reading it means: unusable only for a file that is not a database
    /// or is damaged; nil (keep the file, report it unavailable) for anything else, as a locked iPhone gives.
    static func classify(_ failure: StoreSQLiteFailure) -> FileState? {
        failure.meansDamaged ? .unusable : nil
    }

    /// The names SQLite pairs with a database file.
    private static let journalSuffixes = ["-journal", "-wal", "-shm"]
    private static let setAsideSuffixes = [""] + journalSuffixes

    /// The tables each schema version must hold (review round 1 of PR #58, B4: checked for the file's own
    /// version, so a later version's new table is never required of an older file).
    static let requiredTables: [Int: Set<String>] = [
        1: version1Tables,
        2: version2Tables,
        3: version2Tables.union(["recap_schedules", "recap_entries", "recap_entry_sources", "recap_deleted_runs"]),
    ]
    static let version2Tables: Set<String> = version1Tables.union(["todo_lists", "todos", "todo_sources", "todo_chunks", "todo_days"])
    static let version1Tables: Set<String> = ["chats", "messages", "citations", "stars"]

    /// What a file with this `user_version` and these tables is, before its contents are checked: empty,
    /// a version this build reads with every table that version has, or unusable.
    static func verdict(version: Int64, tables: Set<String>,
                        required: [Int: Set<String>] = requiredTables, newest: Int = schemaVersion) -> FileState {
        if version == 0 && tables.isEmpty { return .empty }
        guard version >= 1, version <= Int64(newest), let needed = required[Int(version)],
              tables.isSuperset(of: needed) else { return .unusable }
        return version == Int64(newest) ? .current : .older(Int(version))
    }

    /// Moves the file and any journal beside it to a new name with the same suffixes, so SQLite pairs them
    /// again if the set-aside copy is ever opened. Never deletes.
    private func setFileAside(_ file: URL, in folder: URL) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        // One time for every name tried (round 2, G3).
        let stamp = formatter.string(from: now())
        var base = "assistant-set-aside-\(stamp)"
        var attempt = 1
        // A name is free only when the file and every journal name beside it are: a journal already there
        // would be played into, or overwritten by, the file set aside (review round 1 of PR #58, B2).
        while Self.setAsideSuffixes.contains(where: {
            FileManager.default.fileExists(atPath: folder.appending(path: base + ".sqlite3" + $0).path)
        }) {
            attempt += 1
            base = "assistant-set-aside-\(stamp)-\(attempt)"
        }
        // Journals first: a journal left beside a new database would be played into it.
        for suffix in Self.journalSuffixes {
            let companion = folder.appending(path: Self.fileName + suffix)
            guard FileManager.default.fileExists(atPath: companion.path) else { continue }
            try checkpoint("assistant.setAside.journal")
            try FileManager.default.moveItem(at: companion, to: folder.appending(path: base + ".sqlite3" + suffix))
        }
        try checkpoint("assistant.setAside")
        try FileManager.default.moveItem(at: file, to: folder.appending(path: base + ".sqlite3"))
        setAside.append(base + ".sqlite3")
    }

    /// Forward-only migrations, each in one transaction with its new `user_version`.
    private func migrate(_ db: StoreDatabase, from version: Int) throws {
        if version < 1 {
            try transaction(db, step: "assistant.migrate.1.commit") {
                try db.execute("""
                    CREATE TABLE chats (
                        id TEXT PRIMARY KEY NOT NULL,
                        title TEXT NOT NULL,
                        created REAL NOT NULL,
                        updated REAL NOT NULL
                    )
                    """)
                try db.execute("""
                    CREATE TABLE messages (
                        id TEXT PRIMARY KEY NOT NULL,
                        chat_id TEXT NOT NULL,
                        position INTEGER NOT NULL,
                        role TEXT NOT NULL CHECK (role IN ('question', 'answer')),
                        question_id TEXT,
                        text TEXT NOT NULL,
                        scope TEXT,
                        search_text TEXT,
                        kind TEXT,
                        state TEXT,
                        notices TEXT,
                        destination TEXT,
                        sources TEXT,
                        provenance TEXT,
                        results TEXT,
                        created REAL NOT NULL
                    )
                    """)
                try db.execute("CREATE INDEX messages_by_chat ON messages (chat_id, position)")
                try db.execute("CREATE UNIQUE INDEX one_answer_per_question ON messages (question_id) WHERE role = 'answer'")
                try db.execute("CREATE UNIQUE INDEX one_question_per_position ON messages (chat_id, position) WHERE role = 'question'")
                try db.execute("""
                    CREATE TABLE citations (
                        message_id TEXT NOT NULL,
                        position INTEGER NOT NULL,
                        number INTEGER NOT NULL,
                        recording_id TEXT NOT NULL,
                        ordinal INTEGER NOT NULL,
                        start_offset REAL NOT NULL,
                        end_offset REAL NOT NULL,
                        passage_date REAL NOT NULL,
                        quote TEXT NOT NULL,
                        passage_hash TEXT NOT NULL,
                        recording_revision TEXT,
                        source_version TEXT NOT NULL,
                        PRIMARY KEY (message_id, position)
                    )
                    """)
                try db.execute("""
                    CREATE TABLE stars (
                        recording_id TEXT NOT NULL,
                        start_offset REAL NOT NULL,
                        end_offset REAL NOT NULL,
                        ordinal INTEGER NOT NULL,
                        passage_hash TEXT NOT NULL,
                        passage_date REAL NOT NULL,
                        created REAL NOT NULL,
                        PRIMARY KEY (recording_id, start_offset)
                    )
                    """)
                try db.execute("PRAGMA user_version = 1")
            }
        }
        if version < 2 {
            try transaction(db, step: "assistant.migrate.2.commit") { try Self.createTodoTables(db, checkpoint: checkpoint) }
        }
        if version < 3 {
            try transaction(db, step: "assistant.migrate.3.commit") { try Self.createRecapTables(db, checkpoint: checkpoint) }
        }
    }
}
#endif
