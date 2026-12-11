#if canImport(SQLite3)
import Foundation
import PendantAssistant
import PendantModels

// Phase 4a-1: the to-dos in `assistant.sqlite3`, schema version 2 (docs/keeper-ai-design.md §5.1, §16).
// They are the owner's decisions, so they live here, backed up, and are never rebuilt; only undecided
// suggestions are ever replaced. Each write is one transaction with its own fault step
// (`AssistantStoreFaultTests`):
//
// - `todo_lists`: Keeper's own list (`TodoList.defaultID`, made by the migration) and the owner's.
// - `todos`: one row per to-do: its list, text, state, due day and time, origin, the day it was said or made,
//   when it was made and changed, the chunk fingerprint it was pulled from, the model and prompt version, the
//   edited flag, the dedupe key and the quote marks (`TodoDedupe.quoteMarks`).
// - `todo_sources`: a pulled to-do's passages: recording ID, ordinal, start and end offsets, the passage's
//   time, the quote, the passage hash, the recording revision and the transcript version.
// - `todo_chunks`: per day, each chunk of its allowed passages already pulled, with the writer and the chunks it
//   leans on: those whose undecided suggestion left one of its candidates out as already listed.
// - `todo_days`: per day pulled whole, the fingerprint of its allowed passages and the writer.

extension AssistantStore: TodoStore {
    /// Creates version 2's tables. `checkpoint` runs between them (the fault harness's step
    /// `assistant.migrate.2.tables`), so a fault in the middle of the upgrade is tested as well as one at its commit.
    static func createTodoTables(_ db: StoreDatabase, checkpoint: (String) throws -> Void = { _ in }) throws {
        try db.execute("""
            CREATE TABLE todo_lists (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                position INTEGER NOT NULL,
                created REAL NOT NULL
            )
            """)
        // Keeper's own list. Its time is fixed, so every upgrade writes the same row.
        try db.execute("INSERT INTO todo_lists (id, name, position, created) VALUES (?, ?, 0, 0)",
                       [.text(TodoList.defaultID), .text(TodoList.defaultName)])
        try checkpoint("assistant.migrate.2.tables")
        try db.execute("""
            CREATE TABLE todos (
                id TEXT PRIMARY KEY NOT NULL,
                list_id TEXT NOT NULL,
                text TEXT NOT NULL,
                state TEXT NOT NULL CHECK (state IN ('suggested', 'accepted', 'dismissed', 'done')),
                due_day TEXT,
                due_time TEXT,
                origin TEXT NOT NULL CHECK (origin IN ('extracted', 'manual')),
                day TEXT NOT NULL,
                created REAL NOT NULL,
                updated REAL NOT NULL,
                source_fingerprint TEXT,
                model_id TEXT,
                prompt_version TEXT,
                edited INTEGER NOT NULL DEFAULT 0,
                dedupe_key TEXT,
                quote_marks TEXT
            )
            """)
        try db.execute("CREATE INDEX todos_by_day ON todos (day, source_fingerprint)")
        try db.execute("CREATE INDEX todos_by_list ON todos (list_id)")
        try db.execute("""
            CREATE TABLE todo_sources (
                todo_id TEXT NOT NULL,
                position INTEGER NOT NULL,
                recording_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                start_offset REAL NOT NULL,
                end_offset REAL NOT NULL,
                passage_date REAL NOT NULL,
                quote TEXT NOT NULL,
                passage_hash TEXT NOT NULL,
                recording_revision TEXT,
                source_version TEXT NOT NULL,
                PRIMARY KEY (todo_id, position)
            )
            """)
        try db.execute("CREATE INDEX todo_sources_by_recording ON todo_sources (recording_id)")
        try db.execute("""
            CREATE TABLE todo_chunks (
                day TEXT NOT NULL,
                chunk TEXT NOT NULL,
                writer TEXT NOT NULL,
                updated REAL NOT NULL,
                leans_on TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (day, chunk)
            )
            """)
        try db.execute("""
            CREATE TABLE todo_days (
                day TEXT PRIMARY KEY NOT NULL,
                fingerprint TEXT NOT NULL,
                writer TEXT NOT NULL,
                updated REAL NOT NULL
            )
            """)
        try db.execute("PRAGMA user_version = 2")
    }

    // MARK: Reading

    public func todoLists() throws -> [TodoList] {
        let db = try requireOpen()
        var lists: [TodoList] = []
        try read(db) {
            try db.query("SELECT id, name, position, created FROM todo_lists ORDER BY position, created, id") { row in
                lists.append(TodoList(id: row.text(0), name: row.text(1), position: Int(row.integer(2)),
                                      created: Date(timeIntervalSinceReferenceDate: row.real(3))))
            }
        }
        return lists
    }

    public func todos() throws -> [Todo] {
        let db = try requireOpen()
        var found: [Todo] = []
        try read(db) { found = try readTodos(db, where: "1", []) }
        return found
    }

    public func todo(_ id: String) throws -> Todo? {
        let db = try requireOpen()
        var found: [Todo] = []
        try read(db) { found = try readTodos(db, where: "id = ?", [.text(id)]) }
        return found.first
    }

    public func todoDays() throws -> [TodoDayRecord] {
        let db = try requireOpen()
        var days: [TodoDayRecord] = []
        try read(db) {
            try db.query("SELECT day, fingerprint, writer, updated FROM todo_days ORDER BY day") { row in
                days.append(TodoDayRecord(day: row.text(0), fingerprint: row.text(1), writer: row.text(2),
                                          updated: Date(timeIntervalSinceReferenceDate: row.real(3))))
            }
        }
        return days
    }

    public func todoChunks(onDay day: String) throws -> [String: String] {
        let db = try requireOpen()
        var chunks: [String: String] = [:]
        try read(db) {
            try db.query("SELECT chunk, writer FROM todo_chunks WHERE day = ?", [.text(day)]) { chunks[$0.text(0)] = $0.text(1) }
        }
        return chunks
    }

    /// To-dos matching `condition`, oldest first, each with its sources, read in the caller's transaction.
    func readTodos(_ db: StoreDatabase, where condition: String, _ arguments: [StoreValue]) throws -> [Todo] {
        var todos: [Todo] = []
        try db.query("""
            SELECT id, list_id, text, state, due_day, due_time, origin, day, created, updated, source_fingerprint, model_id,
                   prompt_version, edited, dedupe_key, quote_marks
            FROM todos WHERE \(condition) ORDER BY created, id
            """, arguments) { row in
            let due = row.optionalText(4).map { TodoDue(day: $0, time: row.optionalText(5)) }
            todos.append(Todo(id: row.text(0), listID: row.text(1), text: row.text(2),
                              state: TodoState(rawValue: row.text(3)) ?? .suggested, due: due,
                              origin: TodoOrigin(rawValue: row.text(6)) ?? .manual, day: row.text(7),
                              created: Date(timeIntervalSinceReferenceDate: row.real(8)),
                              updated: Date(timeIntervalSinceReferenceDate: row.real(9)),
                              sourceFingerprint: row.optionalText(10), modelID: row.optionalText(11),
                              promptVersion: row.optionalText(12), edited: row.integer(13) != 0, dedupeKey: row.optionalText(14),
                              quoteMarks: row.optionalText(15)))
        }
        guard !todos.isEmpty else { return [] }
        var sources: [String: [TodoSource]] = [:]
        let wanted = Set(todos.map(\.id))
        try db.query("""
            SELECT todo_id, recording_id, ordinal, start_offset, end_offset, passage_date, quote, passage_hash, recording_revision,
                   source_version
            FROM todo_sources ORDER BY todo_id, position
            """) { row in
            let id = row.text(0)
            guard wanted.contains(id) else { return }
            sources[id, default: []].append(TodoSource(recordingID: row.text(1), ordinal: Int(row.integer(2)), startOffset: row.real(3),
                                                       endOffset: row.real(4), date: Date(timeIntervalSinceReferenceDate: row.real(5)),
                                                       quote: row.text(6), passageHash: row.text(7),
                                                       recordingRevision: row.optionalText(8), sourceVersion: row.text(9)))
        }
        for index in todos.indices { todos[index].sources = sources[todos[index].id] ?? [] }
        return todos
    }

    // MARK: The charging run

    @discardableResult
    public func beginTodoDay(_ day: String, keeping chunks: Set<String>,
                             stillCurrent: @escaping @Sendable () -> Bool) throws -> TodoDayStart {
        let db = try requireOpen()
        var start = TodoDayStart(kept: chunks, removed: 0)
        try transaction(db, step: "assistant.todo.day.begin.commit", stillCurrent: stillCurrent) {
            var stale: Set<ChunkRef> = []
            try db.query("SELECT chunk FROM todo_chunks WHERE day = ?", [.text(day)]) { row in
                if !chunks.contains(row.text(0)) { stale.insert(ChunkRef(day: day, chunk: row.text(0))) }
            }
            var unchunked: [String] = []
            try db.query("SELECT id, source_fingerprint FROM todos WHERE day = ? AND \(Self.undecided)", [.text(day)]) { row in
                guard let chunk = row.optionalText(1) else { return unchunked.append(row.text(0)) }
                if !chunks.contains(chunk) { stale.insert(ChunkRef(day: day, chunk: chunk)) }
            }
            for id in unchunked { try deleteTodoRow(id, in: db) }
            let dropped = try dropChunks(stale, in: db)
            try db.execute("DELETE FROM todo_days WHERE day = ?", [.text(day)])
            start = TodoDayStart(kept: chunks.subtracting(dropped.chunks.filter { $0.day == day }.map(\.chunk)),
                                 removed: unchunked.count + dropped.removed)
        }
        return start
    }

    @discardableResult
    public func storeTodoChunk(_ suggestions: TodoChunkSuggestions, makeID: @escaping @Sendable () -> String,
                               stillCurrent: @escaping @Sendable () -> Bool) throws -> Int {
        let db = try requireOpen()
        var added = 0
        try transaction(db, step: "assistant.todo.chunk.commit", stillCurrent: stillCurrent) {
            // The chunk's earlier undecided suggestions go; one the new answer repeats keeps its ID, list and when it
            // was first suggested, so pulling a chunk again to the same answer changes no ID.
            let earlier = try readTodos(db, where: """
                day = ? AND source_fingerprint = ? AND \(Self.undecided)
                """, [.text(suggestions.day), .text(suggestions.chunk)])
            for todo in earlier { try deleteTodoRow(todo.id, in: db) }
            // Everything else that could be the same item: the day's other to-dos, and any to-do drawing on the
            // same recordings (a day moved by a re-transcription keeps its decisions).
            let recordings = Set(suggestions.candidates.flatMap { $0.sources.map(\.recordingID) })
            var others = try readTodos(db, where: "day = ?", [.text(suggestions.day)])
            if !recordings.isEmpty {
                let marks = Array(repeating: "?", count: recordings.count).joined(separator: ", ")
                let near = try readTodos(db, where: """
                    day <> ? AND id IN (SELECT todo_id FROM todo_sources WHERE recording_id IN (\(marks)))
                    """, [.text(suggestions.day)] + recordings.sorted().map(StoreValue.text))
                others += near
            }
            let this = ChunkRef(day: suggestions.day, chunk: suggestions.chunk)
            var leansOn: Set<ChunkRef> = []
            // Earlier suggestions whose ID a candidate took: each at most once (Codex review, PR #62, r4893885483).
            var reused: Set<String> = []
            for candidate in suggestions.candidates {
                let same = others.filter { TodoDedupe.suppresses($0, candidate) }
                guard same.isEmpty else {
                    // Left out. When only undecided suggestions of other chunks list it, this chunk leans on theirs:
                    // should one go with its chunk, this chunk is pulled again (`dropChunks`), so the item is listed
                    // from here. The owner's decisions are for good.
                    if same.allSatisfy(\.isUndecided) {
                        leansOn.formUnion(same.compactMap { todo in todo.sourceFingerprint.map { ChunkRef(day: todo.day, chunk: $0) } })
                    }
                    continue
                }
                // One the new answer repeats: the same key from the same passage, not yet taken. Two candidates with one
                // key from two recordings each keep their own.
                let previous = earlier.first { todo in
                    !reused.contains(todo.id) && todo.dedupeKey == candidate.dedupeKey
                        && todo.sources.contains { one in candidate.sources.contains { TodoDedupe.overlaps(one, $0) } }
                }
                if let previous { reused.insert(previous.id) }
                let todo = Todo(id: previous?.id ?? makeID(), listID: previous?.listID ?? TodoList.defaultID, text: candidate.text,
                                state: .suggested, due: candidate.due, origin: .extracted, day: suggestions.day,
                                created: previous?.created ?? suggestions.made, updated: suggestions.made,
                                sourceFingerprint: suggestions.chunk, modelID: suggestions.modelID,
                                promptVersion: suggestions.promptVersion, dedupeKey: candidate.dedupeKey,
                                quoteMarks: candidate.quoteMarks, sources: candidate.sources)
                try insertTodo(todo, in: db)
                others.append(todo)
                added += 1
            }
            leansOn.remove(this)
            try db.execute("INSERT OR REPLACE INTO todo_chunks (day, chunk, writer, updated, leans_on) VALUES (?, ?, ?, ?, ?)",
                           [.text(suggestions.day), .text(suggestions.chunk), .text(suggestions.writer),
                            .real(suggestions.made.timeIntervalSinceReferenceDate), .text(ChunkRef.encode(leansOn))])
            // A suggestion this chunk listed before and lists no more: every chunk leaning on this one is pulled
            // again, as when a chunk goes (C3).
            if earlier.contains(where: { !reused.contains($0.id) }) {
                try dropChunks(leaningOn: this, in: db)
            }
        }
        return added
    }

    public func finishTodoDay(_ record: TodoDayRecord, stillCurrent: @escaping @Sendable () -> Bool) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.todo.day.finish.commit", stillCurrent: stillCurrent) {
            try db.execute("INSERT OR REPLACE INTO todo_days (day, fingerprint, writer, updated) VALUES (?, ?, ?, ?)",
                           [.text(record.day), .text(record.fingerprint), .text(record.writer),
                            .real(record.updated.timeIntervalSinceReferenceDate)])
        }
    }

    public func undecidedSuggestionRecordings() throws -> (recordings: Set<String>, unsourced: Bool) {
        let db = try requireOpen()
        var result: (recordings: Set<String>, unsourced: Bool) = ([], false)
        try read(db) {
            for todo in try readTodos(db, where: Self.undecided, []) {
                if todo.sources.isEmpty { result.unsourced = true }
                result.recordings.formUnion(todo.sources.map(\.recordingID))
            }
        }
        return result
    }

    @discardableResult
    public func removeUndecidedSuggestions(judged: Set<String>, marked: Set<String>, everything: Bool) throws -> Int {
        let db = try requireOpen()
        var removed = 0
        try transaction(db, step: "assistant.todo.purge.commit") {
            // Read again under the write lock: a suggestion stored since the marks were judged never stays.
            let gone = try readTodos(db, where: Self.undecided, []).filter { todo in
                let recordings = Set(todo.sources.map(\.recordingID))
                return everything || recordings.isEmpty || !recordings.isSubset(of: judged) || !recordings.isDisjoint(with: marked)
            }
            // Remove all direct matches first. The cascade then counts only additional rows,
            // even if a dependent chunk contained suggestions that were themselves marked.
            for todo in gone { try deleteTodoRow(todo.id, in: db) }
            removed = gone.count
            for todo in gone {
                // The day is pulled again from its allowed passages, without the Private ones.
                try db.execute("DELETE FROM todo_chunks WHERE day = ? AND chunk = ?", [.text(todo.day), .optional(todo.sourceFingerprint)])
                try db.execute("DELETE FROM todo_days WHERE day = ?", [.text(todo.day)])
                // A chunk that leaned on this suggestion's chunk is pulled again too, as the item it left out may have
                // been this one (C3). The chunk's other suggestions, from recordings still allowed, stay listed: a
                // later run that finds their chunk gone drops them with every chunk leaning on them
                // (`beginTodoDay`), so their items are listed again from where they are still said.
                if let chunk = todo.sourceFingerprint {
                    removed += try dropChunks(leaningOn: ChunkRef(day: todo.day, chunk: chunk), in: db).removed
                }
            }
        }
        return removed
    }

    static let undecided = "origin = 'extracted' AND state = 'suggested' AND edited = 0"

    /// One chunk of one day, as `todo_chunks` keys it.
    struct ChunkRef: Hashable {
        let day: String
        let chunk: String

        /// As `todo_chunks.leans_on` keeps a set of them: one `day chunk` per line, sorted.
        static func encode(_ refs: Set<ChunkRef>) -> String {
            refs.map { "\($0.day) \($0.chunk)" }.sorted().joined(separator: "\n")
        }

        static func decode(_ text: String) -> Set<ChunkRef> {
            Set(text.split(separator: "\n").compactMap { line -> ChunkRef? in
                guard let space = line.firstIndex(of: " ") else { return nil }
                return ChunkRef(day: String(line[..<space]), chunk: String(line[line.index(after: space)...]))
            })
        }
    }

    /// Drops `chunks` and every chunk leaning on one dropped, however many steps away (review round 1, C3): their
    /// undecided suggestions, their records and their days' records go, in the caller's transaction, so each is
    /// pulled again. A chunk leans on another when one of its candidates was left out as already listed by an
    /// undecided suggestion of the other (`storeTodoChunk`). Returns the chunks dropped and how many suggestions
    /// went.
    @discardableResult
    func dropChunks(_ chunks: Set<ChunkRef>, in db: StoreDatabase) throws -> (chunks: Set<ChunkRef>, removed: Int) {
        guard !chunks.isEmpty else { return ([], 0) }
        return try drop(leaningClosure(of: chunks, sparing: nil, in: db), in: db)
    }

    /// Drops every chunk leaning on `chunk`, however many steps away, as `dropChunks` does, but never `chunk`.
    @discardableResult
    func dropChunks(leaningOn chunk: ChunkRef, in db: StoreDatabase) throws -> (chunks: Set<ChunkRef>, removed: Int) {
        var dropped = try leaningClosure(of: [chunk], sparing: chunk, in: db)
        dropped.remove(chunk)
        return try drop(dropped, in: db)
    }

    /// `chunks` and every chunk leaning on one of them, however many steps away, except `spared`.
    private func leaningClosure(of chunks: Set<ChunkRef>, sparing spared: ChunkRef?, in db: StoreDatabase) throws -> Set<ChunkRef> {
        var leaning: [(chunk: ChunkRef, on: Set<ChunkRef>)] = []
        try db.query("SELECT day, chunk, leans_on FROM todo_chunks WHERE leans_on <> ''") { row in
            leaning.append((ChunkRef(day: row.text(0), chunk: row.text(1)), ChunkRef.decode(row.text(2))))
        }
        var dropped = chunks
        var grew = true
        while grew {
            grew = false
            for entry in leaning where entry.chunk != spared && !dropped.contains(entry.chunk) && !entry.on.isDisjoint(with: dropped) {
                dropped.insert(entry.chunk)
                grew = true
            }
        }
        return dropped
    }

    private func drop(_ dropped: Set<ChunkRef>, in db: StoreDatabase) throws -> (chunks: Set<ChunkRef>, removed: Int) {
        var removed = 0
        for chunk in dropped {
            var ids: [String] = []
            try db.query("SELECT id FROM todos WHERE day = ? AND source_fingerprint = ? AND \(Self.undecided)",
                         [.text(chunk.day), .text(chunk.chunk)]) { ids.append($0.text(0)) }
            for id in ids { try deleteTodoRow(id, in: db) }
            removed += ids.count
            try db.execute("DELETE FROM todo_chunks WHERE day = ? AND chunk = ?", [.text(chunk.day), .text(chunk.chunk)])
            try db.execute("DELETE FROM todo_days WHERE day = ?", [.text(chunk.day)])
        }
        return (dropped, removed)
    }

    // MARK: The owner

    public func addTodo(_ todo: Todo) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.todo.add.commit") {
            try requireList(todo.listID, in: db)
            try insertTodo(todo, in: db)
        }
    }

    public func setTodoState(_ id: String, to state: TodoState, at date: Date) throws {
        try update(id, step: "assistant.todo.state.commit", "state = ?, updated = ?", [.text(state.rawValue), .real(date.timeIntervalSinceReferenceDate)])
    }

    public func editTodoText(_ id: String, to text: String, at date: Date) throws {
        try update(id, step: "assistant.todo.edit.commit", "text = ?, edited = 1, updated = ?", [.text(text), .real(date.timeIntervalSinceReferenceDate)])
    }

    public func setTodoDue(_ id: String, to due: TodoDue?, at date: Date) throws {
        try update(id, step: "assistant.todo.due.commit", "due_day = ?, due_time = ?, edited = 1, updated = ?",
                   [.optional(due?.day), .optional(due?.time), .real(date.timeIntervalSinceReferenceDate)])
    }

    public func moveTodo(_ id: String, toList listID: String, at date: Date) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.todo.move.commit") {
            try requireList(listID, in: db)
            try requireTodo(id, in: db)
            try db.execute("UPDATE todos SET list_id = ?, edited = 1, updated = ? WHERE id = ?",
                           [.text(listID), .real(date.timeIntervalSinceReferenceDate), .text(id)])
        }
    }

    public func deleteTodo(_ id: String, at date: Date) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.todo.delete.commit") {
            guard let todo = try readTodos(db, where: "id = ?", [.text(id)]).first else { throw TodoNotFound(id: id) }
            if todo.origin == .manual {
                try deleteTodoRow(id, in: db)
            } else {
                // A dismissed marker with no text and no quote: its dedupe key, quote marks and passage times keep
                // the same item from coming back.
                try db.execute("UPDATE todos SET text = '', state = 'dismissed', due_day = NULL, due_time = NULL, updated = ? WHERE id = ?",
                               [.real(date.timeIntervalSinceReferenceDate), .text(id)])
                try db.execute("UPDATE todo_sources SET quote = '' WHERE todo_id = ?", [.text(id)])
            }
        }
    }

    public func createTodoList(_ list: TodoList) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.list.create.commit") {
            try db.execute("INSERT INTO todo_lists (id, name, position, created) VALUES (?, ?, ?, ?)",
                           [.text(list.id), .text(list.name), .integer(Int64(list.position)), .real(list.created.timeIntervalSinceReferenceDate)])
        }
    }

    public func renameTodoList(_ id: String, to name: String) throws {
        let db = try requireOpen()
        try transaction(db, step: "assistant.list.rename.commit") {
            try requireList(id, in: db)
            try db.execute("UPDATE todo_lists SET name = ? WHERE id = ?", [.text(name), .text(id)])
        }
    }

    public func deleteTodoList(_ id: String) throws {
        guard id != TodoList.defaultID else { throw TodoDefaultListKept() }
        let db = try requireOpen()
        try transaction(db, step: "assistant.list.delete.commit") {
            try requireList(id, in: db)
            try db.execute("UPDATE todos SET list_id = ? WHERE list_id = ?", [.text(TodoList.defaultID), .text(id)])
            try db.execute("DELETE FROM todo_lists WHERE id = ?", [.text(id)])
        }
    }

    // MARK: Rows

    private func update(_ id: String, step: String, _ assignments: String, _ arguments: [StoreValue]) throws {
        let db = try requireOpen()
        try transaction(db, step: step) {
            try requireTodo(id, in: db)
            try db.execute("UPDATE todos SET \(assignments) WHERE id = ?", arguments + [.text(id)])
        }
    }

    private func requireTodo(_ id: String, in db: StoreDatabase) throws {
        guard try exists(db, "SELECT 1 FROM todos WHERE id = ?", [.text(id)]) else { throw TodoNotFound(id: id) }
    }

    private func requireList(_ id: String, in db: StoreDatabase) throws {
        guard try exists(db, "SELECT 1 FROM todo_lists WHERE id = ?", [.text(id)]) else { throw TodoNotFound(id: id) }
    }

    private func insertTodo(_ todo: Todo, in db: StoreDatabase) throws {
        try db.execute("""
            INSERT INTO todos (id, list_id, text, state, due_day, due_time, origin, day, created, updated, source_fingerprint,
                               model_id, prompt_version, edited, dedupe_key, quote_marks)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(todo.id), .text(todo.listID), .text(todo.text), .text(todo.state.rawValue), .optional(todo.due?.day),
                  .optional(todo.due?.time), .text(todo.origin.rawValue), .text(todo.day),
                  .real(todo.created.timeIntervalSinceReferenceDate), .real(todo.updated.timeIntervalSinceReferenceDate),
                  .optional(todo.sourceFingerprint), .optional(todo.modelID), .optional(todo.promptVersion),
                  .integer(todo.edited ? 1 : 0), .optional(todo.dedupeKey), .optional(todo.quoteMarks)])
        for (position, source) in todo.sources.enumerated() {
            try db.execute("""
                INSERT INTO todo_sources (todo_id, position, recording_id, ordinal, start_offset, end_offset, passage_date, quote,
                                          passage_hash, recording_revision, source_version)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(todo.id), .integer(Int64(position)), .text(source.recordingID), .integer(Int64(source.ordinal)),
                      .real(source.startOffset), .real(source.endOffset), .real(source.date.timeIntervalSinceReferenceDate),
                      .text(source.quote), .text(source.passageHash), .optional(source.recordingRevision), .text(source.sourceVersion)])
        }
    }

    private func deleteTodoRow(_ id: String, in db: StoreDatabase) throws {
        try db.execute("DELETE FROM todo_sources WHERE todo_id = ?", [.text(id)])
        try db.execute("DELETE FROM todos WHERE id = ?", [.text(id)])
    }
}
#endif
