#if canImport(SQLite3)
import Foundation
import PendantAssistant
@testable import PendantAssistantStore
import PendantModels
import Testing

// Phase 4a-1: the to-dos in `assistant.sqlite3` (schema version 2). A version 1 file is upgraded keeping its
// history; the owner's decisions (Keep, Dismiss, Done, any edit) survive every regeneration; a dismissed or
// deleted item never comes back, even reworded after a re-transcription; a Private mark removes only
// undecided suggestions; a commit whose privacy check fails writes nothing; and a locked iPhone's file reads
// as unavailable, never as damaged. The fault harness (`AssistantStoreFaultTests`) covers every write step
// with `TodoSeed`. Synthetic data only. macOS (SQLite3).

/// Hands out the given IDs in order, then numbered ones.
final class TodoIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String]
    private var count = 0

    init(_ names: [String]) { self.names = names }

    func next() -> String {
        lock.withLock {
            count += 1
            return names.isEmpty ? "made-\(count)" : names.removeFirst()
        }
    }
}

enum TodoSeed {
    static let day = "2026-12-02"
    static let recording1 = "synthdev:1:epoch1:100:0"
    static let recording2 = "synthdev:1:epoch1:200:0"
    static let chunk1 = "chunk-1"
    static let chunk2 = "chunk-2"
    static let writer = "apple/system#todos-1"
    static let home = TodoList(id: "home", name: "Home", position: 1, created: storeDate(500))

    static func source(_ recording: String, _ ordinal: Int, _ quote: String) -> TodoSource {
        TodoSource(recordingID: recording, ordinal: ordinal, startOffset: Double(ordinal) * 10, endOffset: Double(ordinal) * 10 + 9,
                   date: storeDate(Double(ordinal)), quote: quote, passageHash: "hash-\(recording)-\(ordinal)",
                   recordingRevision: ordinal == 1 ? nil : "rev-\(ordinal)", sourceVersion: "v1")
    }

    static func chunk(_ fingerprint: String, _ candidates: [TodoCandidate], made: Double, day: String = day) -> TodoChunkSuggestions {
        TodoChunkSuggestions(day: day, chunk: fingerprint, writer: writer, modelID: "apple/system", promptVersion: TodoExtraction.promptVersion,
                             candidates: candidates, made: storeDate(made))
    }

    static let kite = TodoCandidate(text: "Buy the blue kite", due: TodoDue(day: "2026-12-04"),
                                    sources: [source(recording1, 1, "buy the blue kite")])
    static let lantern = TodoCandidate(text: "Call Rowan about the lantern", due: nil,
                                       sources: [source(recording1, 3, "call Rowan about the lantern")])
    static let ferry = TodoCandidate(text: "Book the early ferry", due: TodoDue(day: "2026-12-03", time: "07:15"),
                                     sources: [source(recording2, 2, "book the early ferry")])
    static let umbrella = TodoCandidate(text: "Pack an umbrella", due: nil, sources: [source(recording2, 4, "pack an umbrella")])
    static let books = TodoCandidate(text: "Return the library books", due: nil, sources: [source(recording1, 5, "return the library books")])
    static let garden = TodoCandidate(text: "Water the garden", due: nil, sources: [source(recording2, 6, "water the garden")])

    static let newChunk = chunk("chunk-3", [garden], made: 700)
    /// Chunk 1 pulled again: the kite again (s1 keeps its ID), the lantern the owner kept, and a new item.
    static let chunk1Again = chunk(chunk1, [kite, lantern, books], made: 700)
    static let finished = TodoDayRecord(day: day, fingerprint: "day-2", writer: writer, updated: storeDate(700))
    static let manual = Todo(id: "m1", listID: "home", text: "Fix the gate", state: .accepted, origin: .manual, day: day,
                             created: storeDate(550), updated: storeDate(550))
    static let newManual = Todo(id: "m2", text: "Mail the parcel", state: .accepted, origin: .manual, day: "2026-12-03",
                                created: storeDate(800), updated: storeDate(800))

    static func ids(_ names: [String] = []) -> @Sendable () -> String {
        let ids = TodoIDs(names)
        return { ids.next() }
    }

    /// A list of the owner's; one day pulled whole in two chunks: an undecided suggestion (s1), a kept one
    /// (a1), another undecided (s2) and a dismissed one (d1); and a New to-do (m1) in the owner's list.
    static func fill(_ store: AssistantStore) async throws {
        try await store.createTodoList(home)
        try await store.storeTodoChunk(chunk(chunk1, [kite, lantern], made: 510), makeID: ids(["s1", "a1"]), stillCurrent: { true })
        try await store.storeTodoChunk(chunk(chunk2, [ferry, umbrella], made: 520), makeID: ids(["s2", "d1"]), stillCurrent: { true })
        try await store.setTodoState("a1", to: .accepted, at: storeDate(530))
        try await store.setTodoState("d1", to: .dismissed, at: storeDate(540))
        try await store.addTodo(manual)
        try await store.finishTodoDay(TodoDayRecord(day: day, fingerprint: "day-1", writer: writer, updated: storeDate(560)),
                                      stillCurrent: { true })
    }

    /// Turns a store into the genuine version 1 file phase 3b wrote: the same version 1 tables, created by the same
    /// statements, with none of version 2's or 3's and `user_version` 1.
    static func makeVersionOne(_ store: AssistantStore) async throws {
        for table in ["todo_lists", "todos", "todo_sources", "todo_chunks", "todo_days",
                      "recap_schedules", "recap_entries", "recap_entry_sources", "recap_deleted_runs"] {
            try await store.executeForTests("DROP TABLE \(table)")
        }
        try await store.executeForTests("PRAGMA user_version = 1")
    }
}

func todoStore(_ support: URL) async throws -> AssistantStore {
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    try await TodoSeed.fill(store)
    return store
}

func tableNames(_ support: URL) throws -> Set<String> {
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var tables: Set<String> = []
    try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert($0.text(0)) }
    return tables
}

// MARK: Schema version 2

@Test func aVersionOneFileIsUpgradedKeepingItsHistory() async throws {
    let support = try storeTemporaryDirectory()
    let old = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(old)
    let history = try await snapshot(of: old)
    try await TodoSeed.makeVersionOne(old)
    await old.close()
    #expect(try tableNames(support) == AssistantStore.requiredTables[1])

    let store = AssistantStore(support: support, now: { storeDate(1) })
    let upgraded = try await snapshot(of: store)
    #expect(upgraded.chats == history.chats)
    #expect(upgraded.turns == history.turns)
    #expect(upgraded.stars == history.stars)
    #expect(upgraded.lists == [StoreSnapshot.keepersList])
    #expect(upgraded.todos.isEmpty)
    // Every later version's tables are added in its own step: a version 1 file reaches this build's version.
    #expect(try tableNames(support) == AssistantStore.requiredTables[AssistantStore.schemaVersion])
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var version: Int64 = -1
    try db.query("PRAGMA user_version") { version = $0.integer(0) }
    #expect(version == Int64(AssistantStore.schemaVersion))
    // Nothing was set aside: the upgrade kept the file.
    #expect(try FileManager.default.contentsOfDirectory(atPath: storeLibrary(support).path).allSatisfy { $0.hasPrefix("assistant.sqlite3") })
}

// MARK: Regeneration and the owner's decisions

@Test func aRegeneratedChunkKeepsTheOwnersDecisionsAndUndecidedIDs() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    let added = try await store.storeTodoChunk(TodoSeed.chunk1Again, makeID: TodoSeed.ids(["new-1", "new-2"]), stillCurrent: { true })
    #expect(added == 2)
    let todos = try await store.todos()
    // The kept lantern is not listed twice; the kite keeps its ID and when it was first suggested.
    #expect(todos.filter { $0.text == "Call Rowan about the lantern" }.map(\.id) == ["a1"])
    let kite = try #require(todos.first { $0.text == "Buy the blue kite" })
    #expect(kite.id == "s1")
    #expect(kite.created == storeDate(510))
    #expect(kite.updated == storeDate(700))
    #expect(todos.first { $0.text == "Return the library books" }?.id == "new-1")
    #expect(try await store.todo("a1")?.state == .accepted)
    #expect(try await store.todo("d1")?.state == .dismissed)
    #expect(try await store.todo("m1") == TodoSeed.manual)
}

/// Codex review (PR #62, P2, r4893885483): one chunk lists two suggestions with the same key from two recordings ("I
/// need to call tomorrow" said in each). Pulling the chunk again, as after a busy model, keeps both with their IDs: an
/// earlier ID is reused only for a candidate from the same passage, and only once.
@Test func aChunkWithTwoSuggestionsOfOneKeyIsPulledAgainWithTheirIDs() async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    let said = "I need to call tomorrow"
    let one = TodoCandidate(text: said, due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 7, said)])
    let two = TodoCandidate(text: said, due: nil, sources: [TodoSeed.source(TodoSeed.recording2, 7, said)])
    let first = try await store.storeTodoChunk(TodoSeed.chunk("chunk-9", [one, two], made: 600), makeID: TodoSeed.ids(["c1", "c2"]),
                                               stillCurrent: { true })
    #expect(first == 2)
    let again = try? await store.storeTodoChunk(TodoSeed.chunk("chunk-9", [one, two], made: 700), makeID: TodoSeed.ids(["c3", "c4"]),
                                                stillCurrent: { true })
    #expect(again == 2)
    let todos = try await store.todos()
    #expect(todos.count == 2)
    #expect(todos.first { $0.sources.first?.recordingID == TodoSeed.recording1 }?.id == "c1")
    #expect(todos.first { $0.sources.first?.recordingID == TodoSeed.recording2 }?.id == "c2")
    #expect(todos.allSatisfy { $0.updated == storeDate(700) })
}

@Test func anEditedSuggestionIsNeverOverwrittenOrListedAgain() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    try await store.editTodoText("s1", to: "Buy the red kite instead", at: storeDate(600))
    try await store.setTodoDue("s2", to: TodoDue(day: "2026-12-09"), at: storeDate(600))
    try await store.moveTodo("a1", toList: "home", at: storeDate(600))
    try await store.storeTodoChunk(TodoSeed.chunk1Again, makeID: TodoSeed.ids(), stillCurrent: { true })
    try await store.storeTodoChunk(TodoSeed.chunk(TodoSeed.chunk2, [TodoSeed.ferry], made: 700), makeID: TodoSeed.ids(),
                                   stillCurrent: { true })
    let s1 = try #require(try await store.todo("s1"))
    #expect(s1.text == "Buy the red kite instead")
    #expect(s1.edited)
    #expect(s1.state == .suggested)
    #expect(!s1.isUndecided)
    let s2 = try #require(try await store.todo("s2"))
    #expect(s2.due == TodoDue(day: "2026-12-09"))
    #expect(s2.edited)
    #expect(try await store.todo("a1")?.listID == "home")
    // Neither the kite nor the ferry is listed a second time: their edited rows keep what they were pulled as.
    let todos = try await store.todos()
    #expect(todos.filter { $0.text.contains("kite") }.count == 1)
    #expect(todos.filter { $0.text.contains("ferry") }.count == 1)
}

@Test func aDismissedItemNeverComesBackEvenReworded() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    // The same words in another chunk of the day.
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-other", [TodoSeed.umbrella], made: 700), makeID: TodoSeed.ids(),
                                           stillCurrent: { true }) == 0)
    // A re-transcription moved the recording to the next day and reworded the passage: its source overlaps the
    // dismissed one and most of its words are the same.
    var reworded = TodoCandidate(text: "Pack the green umbrella", due: nil,
                                 sources: [TodoSeed.source(TodoSeed.recording2, 4, "pack the green umbrella")])
    reworded.sources[0].startOffset = 41
    reworded.sources[0].endOffset = 50
    reworded.sources[0].passageHash = "hash-retranscribed"
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-retranscribed", [reworded], made: 710, day: "2026-12-03"),
                                           makeID: TodoSeed.ids(), stillCurrent: { true }) == 0)
    #expect(try await store.todos().filter { $0.text.contains("umbrella") }.map(\.id) == ["d1"])
    // Something else said in the same place is still listed.
    var other = TodoCandidate(text: "Feed the neighbour's cat", due: nil, sources: [TodoSeed.source(TodoSeed.recording2, 4, "feed the cat")])
    other.sources[0].startOffset = 42
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-retranscribed", [reworded, other], made: 720, day: "2026-12-03"),
                                           makeID: TodoSeed.ids(), stillCurrent: { true }) == 1)
}

/// Review round 1, C2: a decision on an item the extractive engine pulled holds once the model pulls its chunk
/// again (and the other way round), however differently the two word it: the whole spoken sentence, or a short
/// instruction quoting part of it. It holds for every decision, a deleted item's marker included.
@Test(arguments: ["dismiss", "accept", "done", "delete"])
func aDecisionHoldsWhicheverEngineWordsTheItemAgain(_ decision: String) async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    let day = TodoSeed.day
    let sentence = "I need to call the plumber tomorrow about the leak"
    let pulled = TodoCandidate(text: sentence, due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 7, sentence)])
    let modelWording = TodoCandidate(text: "Call the plumber", due: nil,
                                     sources: [TodoSeed.source(TodoSeed.recording1, 7, "call the plumber tomorrow")])
    let modelAnew = TodoCandidate(text: "Phone the plumber", due: nil,
                                  sources: [TodoSeed.source(TodoSeed.recording1, 7, "need to call the plumber")])
    func decide(_ id: String) async throws {
        switch decision {
        case "dismiss": try await store.setTodoState(id, to: .dismissed, at: storeDate(600))
        case "accept": try await store.setTodoState(id, to: .accepted, at: storeDate(600))
        case "done": try await store.setTodoState(id, to: .done, at: storeDate(600))
        default: try await store.deleteTodo(id, at: storeDate(600))
        }
    }
    let ids = TodoSeed.ids()
    func pull(_ candidate: TodoCandidate, writer: String, made: Double) async throws -> Int {
        try await store.beginTodoDay(day, keeping: [], stillCurrent: { true })
        var chunk = TodoSeed.chunk("chunk-plumber", [candidate], made: made)
        chunk.writer = writer
        return try await store.storeTodoChunk(chunk, makeID: ids, stillCurrent: { true })
    }
    // Extractive first, then the model.
    #expect(try await pull(pulled, writer: TodoWriterKey.extractive, made: 510) == 1)
    let first = try #require(try await store.todos().first)
    try await decide(first.id)
    #expect(try await pull(modelWording, writer: TodoSeed.writer, made: 700) == 0, "\(decision)")
    #expect(try await pull(modelAnew, writer: TodoSeed.writer, made: 710) == 0, "\(decision)")
    #expect(try await store.todos().map(\.id) == [first.id], "\(decision)")

    // The model first, then the extractive engine, on another day's chunk of another recording.
    let other = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    func pullOther(_ candidate: TodoCandidate, writer: String, made: Double) async throws -> Int {
        try await other.beginTodoDay(day, keeping: [], stillCurrent: { true })
        var chunk = TodoSeed.chunk("chunk-plumber", [candidate], made: made)
        chunk.writer = writer
        return try await other.storeTodoChunk(chunk, makeID: ids, stillCurrent: { true })
    }
    let model = TodoCandidate(text: "Call the plumber about the leak", due: nil,
                              sources: [TodoSeed.source(TodoSeed.recording1, 7, "call the plumber tomorrow about the leak")])
    #expect(try await pullOther(model, writer: TodoSeed.writer, made: 510) == 1)
    let kept = try #require(try await other.todos().first)
    switch decision {
    case "dismiss": try await other.setTodoState(kept.id, to: .dismissed, at: storeDate(600))
    case "accept": try await other.setTodoState(kept.id, to: .accepted, at: storeDate(600))
    case "done": try await other.setTodoState(kept.id, to: .done, at: storeDate(600))
    default: try await other.deleteTodo(kept.id, at: storeDate(600))
    }
    #expect(try await pullOther(pulled, writer: TodoWriterKey.extractive, made: 700) == 0, "\(decision)")
    #expect(try await pullOther(modelAnew, writer: TodoSeed.writer, made: 710) == 0, "\(decision)")
    #expect(try await other.todos().map(\.id) == [kept.id], "\(decision)")
    // Another item said in the same passage is still listed.
    let sarah = TodoCandidate(text: "Email Sarah the report", due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 7, "email Sarah the report")])
    #expect(try await pullOther(sarah, writer: TodoSeed.writer, made: 720) == 1, "\(decision)")
}

/// Review round 1, C3: an item said in two chunks is listed once, from the first. When that suggestion goes with
/// its chunk (the chunk changed, or a Private mark removed it), the other chunk is pulled again, so the item is
/// listed from where it is still said.
@Test func anItemListedFromAnotherChunkIsPulledAgainWhenThatChunkGoes() async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    let day = TodoSeed.day
    let first = TodoCandidate(text: "Call the landlord", due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 1, "call the landlord")])
    let again = TodoCandidate(text: "Call the landlord", due: nil, sources: [TodoSeed.source(TodoSeed.recording2, 8, "call the landlord")])
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-a", [first], made: 510), makeID: TodoSeed.ids(["s-a"]), stillCurrent: { true })
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-b", [again], made: 511), makeID: TodoSeed.ids(), stillCurrent: { true }) == 0)
    #expect(Set(try await store.todoChunks(onDay: day).keys) == ["chunk-a", "chunk-b"])
    // Chunk A changed and chunk B did not: A's suggestion goes, and B is no longer counted as pulled.
    try await store.beginTodoDay(day, keeping: ["chunk-b"], stillCurrent: { true })
    #expect(try await store.todos().isEmpty)
    #expect(try await store.todoChunks(onDay: day)["chunk-b"] == nil)

    // The same through a Private mark on A's recording.
    let marked = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    try await marked.storeTodoChunk(TodoSeed.chunk("chunk-a", [first], made: 510), makeID: TodoSeed.ids(["s-a"]), stillCurrent: { true })
    try await marked.storeTodoChunk(TodoSeed.chunk("chunk-b", [again], made: 511), makeID: TodoSeed.ids(), stillCurrent: { true })
    try await marked.removeUndecidedSuggestions(judged: [TodoSeed.recording1, TodoSeed.recording2], marked: [TodoSeed.recording1],
                                                everything: false)
    #expect(try await marked.todos().isEmpty)
    #expect(try await marked.todoChunks(onDay: day).isEmpty)

    // The same when chunk A is pulled again (the model answered this time) and no longer lists the item.
    let repulled = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-a", [first], made: 510), makeID: TodoSeed.ids(["s-a"]), stillCurrent: { true })
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-b", [again], made: 511), makeID: TodoSeed.ids(), stillCurrent: { true })
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-a", [TodoSeed.kite], made: 600), makeID: TodoSeed.ids(["kite"]), stillCurrent: { true })
    #expect(try await repulled.todos().map(\.id) == ["kite"])
    #expect(Set(try await repulled.todoChunks(onDay: day).keys) == ["chunk-a"])
    // Pulled again, chunk B lists the item.
    #expect(try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-b", [again], made: 610), makeID: TodoSeed.ids(["s-b"]),
                                              stillCurrent: { true }) == 1)
    // A chunk whose item an owner's decision left out leans on nothing: it stays when the decided item's chunk is
    // pulled again and drops a suggestion.
    try await repulled.setTodoState("s-b", to: .accepted, at: storeDate(620))
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-b", [again, TodoSeed.garden], made: 625), makeID: TodoSeed.ids(["g"]),
                                      stillCurrent: { true })
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-c", [first], made: 630), makeID: TodoSeed.ids(), stillCurrent: { true })
    try await repulled.storeTodoChunk(TodoSeed.chunk("chunk-b", [], made: 640), makeID: TodoSeed.ids(), stillCurrent: { true })
    #expect(try await repulled.todo("g") == nil)
    #expect(Set(try await repulled.todoChunks(onDay: day).keys) == ["chunk-a", "chunk-b", "chunk-c"])
}

/// Codex review of 8c9cc02: leaning crosses days and chains. Chunk C (third day) leans on chunk B (second day),
/// which leans on chunk A (first day); A going drops B and C with their suggestions and their days' records. Two
/// chunks leaning on each other drop together, and the drop ends.
@Test func leaningChainsAcrossDaysAndACycleEnds() async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    let days = ["2026-12-01", "2026-12-02", "2026-12-03"]
    let landlord = TodoCandidate(text: "Call the landlord", due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 1, "call the landlord")])
    let garden = TodoCandidate(text: "Water the garden", due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 2, "water the garden")])
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-a", [landlord], made: 510, day: days[0]), makeID: TodoSeed.ids(["s-a"]),
                                   stillCurrent: { true })
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-b", [landlord, garden], made: 511, day: days[1]), makeID: TodoSeed.ids(["g-b"]),
                                   stillCurrent: { true })
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-c", [garden], made: 512, day: days[2]), makeID: TodoSeed.ids(),
                                   stillCurrent: { true })
    for day in days {
        try await store.finishTodoDay(TodoDayRecord(day: day, fingerprint: "fp-\(day)", writer: TodoSeed.writer, updated: storeDate(520)),
                                      stillCurrent: { true })
    }
    #expect(Set(try await store.todos().map(\.id)) == ["s-a", "g-b"])
    // Chunk A changed: B and C go with it, however many days away.
    let start = try await store.beginTodoDay(days[0], keeping: ["chunk-a2"], stillCurrent: { true })
    #expect(start.removed == 2)
    #expect(try await store.todos().isEmpty)
    for day in days { #expect(try await store.todoChunks(onDay: day).isEmpty, "\(day)") }
    #expect(try await store.todoDays().isEmpty)

    // A cycle: X lists the landlord; Y leans on X for it and lists the garden; X pulled again to both leans on Y.
    let cycle = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    try await cycle.storeTodoChunk(TodoSeed.chunk("chunk-x", [landlord], made: 510, day: days[0]), makeID: TodoSeed.ids(["x-l"]),
                                   stillCurrent: { true })
    try await cycle.storeTodoChunk(TodoSeed.chunk("chunk-y", [landlord, garden], made: 511, day: days[1]), makeID: TodoSeed.ids(["y-g"]),
                                   stillCurrent: { true })
    try await cycle.storeTodoChunk(TodoSeed.chunk("chunk-x", [landlord, garden], made: 512, day: days[0]), makeID: TodoSeed.ids(),
                                   stillCurrent: { true })
    #expect(Set(try await cycle.todos().map(\.id)) == ["x-l", "y-g"])
    #expect(Set(try await cycle.todoChunks(onDay: days[0]).keys) == ["chunk-x"])
    #expect(Set(try await cycle.todoChunks(onDay: days[1]).keys) == ["chunk-y"])
    let ended = try await cycle.beginTodoDay(days[0], keeping: [], stillCurrent: { true })
    #expect(ended.removed == 2)
    #expect(try await cycle.todos().isEmpty)
    #expect(try await cycle.todoChunks(onDay: days[1]).isEmpty)
}

/// Review round 1, C3: a Private mark removes one suggestion of a chunk and the chunk's record; the chunk's other
/// suggestion, from a recording still allowed, stays listed. Pulled again, the chunk leans on it for that item, and
/// when a later run finds its old chunk gone and drops it, the item is listed again from the new chunk: never lost.
@Test func aSuggestionLeftWithoutItsChunkIsNeverLost() async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    let day = TodoSeed.day
    let secret = TodoCandidate(text: "Renew the passport", due: nil, sources: [TodoSeed.source(TodoSeed.recording1, 1, "renew the passport")])
    let open = TodoCandidate(text: "Water the garden", due: nil, sources: [TodoSeed.source(TodoSeed.recording2, 2, "water the garden")])
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-mixed", [secret, open], made: 510), makeID: TodoSeed.ids(["p", "w"]),
                                   stillCurrent: { true })
    try await store.finishTodoDay(TodoDayRecord(day: day, fingerprint: "day-1", writer: TodoSeed.writer, updated: storeDate(520)),
                                  stillCurrent: { true })
    try await store.removeUndecidedSuggestions(judged: [TodoSeed.recording1, TodoSeed.recording2], marked: [TodoSeed.recording1],
                                               everything: false)
    #expect(try await store.todos().map(\.id) == ["w"])
    #expect(try await store.todoChunks(onDay: day).isEmpty)
    #expect(try await store.todoDays().isEmpty)
    // The next run pulls the day without the Private recording: its one chunk now says only the garden.
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-open", [open], made: 600), makeID: TodoSeed.ids(),
                                           stillCurrent: { true }) == 0)
    // A later run finds a chunk gone and the garden's old chunk with it: the item is listed again, never lost.
    try await store.beginTodoDay(day, keeping: ["chunk-open"], stillCurrent: { true })
    #expect(try await store.todoChunks(onDay: day)["chunk-open"] == nil)
    #expect(try await store.storeTodoChunk(TodoSeed.chunk("chunk-open", [open], made: 700), makeID: TodoSeed.ids(["w2"]),
                                           stillCurrent: { true }) == 1)
    #expect(try await store.todos().filter { $0.text == "Water the garden" }.count == 1)
}

@Test func aDeletedPulledToDoLeavesAMarkerWithNoTextAndNeverComesBack() async throws {
    let support = try storeTemporaryDirectory()
    let store = try await todoStore(support)
    try await store.deleteTodo("a1", at: storeDate(600))
    let marker = try #require(try await store.todo("a1"))
    #expect(marker.text.isEmpty)
    #expect(marker.state == .dismissed)
    #expect(marker.sources.allSatisfy { $0.quote.isEmpty })
    #expect(marker.sources.map(\.startOffset) == [30])
    // Its words are gone from the file (`secure_delete`), but the same item is still recognised.
    #expect(try Data(contentsOf: storeFile(support)).range(of: Data("call Rowan about the lantern".utf8)) == nil)
    #expect(try await store.storeTodoChunk(TodoSeed.chunk1Again, makeID: TodoSeed.ids(), stillCurrent: { true }) == 2)
    #expect(try await store.todos().filter { $0.text.contains("lantern") }.isEmpty)
    // A New to-do is removed whole.
    try await store.deleteTodo("m1", at: storeDate(600))
    #expect(try await store.todo("m1") == nil)
    await #expect(throws: TodoNotFound(id: "m1")) { try await store.deleteTodo("m1", at: storeDate(601)) }
}

@Test func aChangedDayLosesOnlyItsStaleUndecidedSuggestions() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    try await store.beginTodoDay(TodoSeed.day, keeping: [TodoSeed.chunk2], stillCurrent: { true })
    let ids = try await store.todos().map(\.id)
    #expect(!ids.contains("s1"))
    #expect(Set(ids) == ["a1", "s2", "d1", "m1"])
    #expect(try await store.todoChunks(onDay: TodoSeed.day) == [TodoSeed.chunk2: TodoSeed.writer])
    #expect(try await store.todoDays().isEmpty)
}

@Test func aCommitAfterAPrivateMarkWritesNothing() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    let before = try await snapshot(of: store)
    await #expect(throws: TodoPrivacyChanged.self) {
        try await store.storeTodoChunk(TodoSeed.newChunk, makeID: TodoSeed.ids(), stillCurrent: { false })
    }
    await #expect(throws: TodoPrivacyChanged.self) {
        try await store.beginTodoDay(TodoSeed.day, keeping: [], stillCurrent: { false })
    }
    await #expect(throws: TodoPrivacyChanged.self) { try await store.finishTodoDay(TodoSeed.finished, stillCurrent: { false }) }
    #expect(try await snapshot(of: store) == before)
}

// MARK: Private marks

@Test(arguments: [false, true])
func aPurgeCountsEachSuggestionOnceAcrossDependentChunks(dependentFirst: Bool) async throws {
    for everything in [false, true] {
        let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
        // A charging run can give both chunks the same timestamp. The ID then decides the read order.
        try await store.storeTodoChunk(TodoSeed.chunk("a", [TodoSeed.kite], made: 510),
                                       makeID: TodoSeed.ids([dependentFirst ? "z-kite" : "kite"]), stillCurrent: { true })
        // B depends on A for the kite. Its lantern is also marked, its garden is removed only by the cascade.
        try await store.storeTodoChunk(TodoSeed.chunk("b", [TodoSeed.kite, TodoSeed.lantern, TodoSeed.garden], made: dependentFirst ? 510 : 511),
                                       makeID: TodoSeed.ids(["lantern", "garden"]), stillCurrent: { true })
        try await store.addTodo(TodoSeed.newManual)
        let removed = try await store.removeUndecidedSuggestions(judged: [TodoSeed.recording1, TodoSeed.recording2],
                                                                marked: [TodoSeed.recording1], everything: everything)
        #expect(removed == 3)
        #expect(try await store.todos().map(\.id) == [TodoSeed.newManual.id])
        #expect(try await store.todoChunks(onDay: TodoSeed.day).isEmpty)
    }
}

@Test func aPrivateMarkRemovesOnlyUndecidedSuggestionsFromThatRecording() async throws {
    let support = try storeTemporaryDirectory()
    let store = try await todoStore(support)
    let secret = "Synthetic private errand for the purge test"
    try await store.storeTodoChunk(TodoSeed.chunk("chunk-secret", [TodoCandidate(text: secret, due: nil,
                                                                                  sources: [TodoSeed.source(TodoSeed.recording1, 8, secret)])],
                                                  made: 600),
                                   makeID: TodoSeed.ids(["secret"]), stillCurrent: { true })
    #expect(try Data(contentsOf: storeFile(support)).range(of: Data(secret.utf8)) != nil)
    let listed = try await store.undecidedSuggestionRecordings()
    #expect(listed.recordings == [TodoSeed.recording1, TodoSeed.recording2])
    #expect(!listed.unsourced)

    let removed = try await store.removeUndecidedSuggestions(judged: [TodoSeed.recording1, TodoSeed.recording2],
                                                             marked: [TodoSeed.recording1], everything: false)
    #expect(removed == 2)
    #expect(Set(try await store.todos().map(\.id)) == ["a1", "s2", "d1", "m1"])
    // The kept to-do from the same recording stays, with its source.
    #expect(try await store.todo("a1")?.sources.map(\.recordingID) == [TodoSeed.recording1])
    // The day is pulled again from what is still allowed.
    #expect(try await store.todoDays().isEmpty)
    #expect(try await store.todoChunks(onDay: TodoSeed.day) == [TodoSeed.chunk2: TodoSeed.writer])
    #expect(try Data(contentsOf: storeFile(support)).range(of: Data(secret.utf8)) == nil)

    // A recording whose mark could not be judged counts as Private; so does everything when the marks are unknown.
    #expect(try await store.removeUndecidedSuggestions(judged: [], marked: [], everything: false) == 1)
    try await store.storeTodoChunk(TodoSeed.chunk(TodoSeed.chunk2, [TodoSeed.ferry], made: 700), makeID: TodoSeed.ids(),
                                   stillCurrent: { true })
    #expect(try await store.removeUndecidedSuggestions(judged: [TodoSeed.recording2], marked: [], everything: true) == 1)
    #expect(Set(try await store.todos().map(\.id)) == ["a1", "d1", "m1"])
}

// MARK: Lists

@Test func listsAreCreatedRenamedAndDeletedWithTheirToDosKept() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    #expect(try await store.todoLists().map(\.id) == [TodoList.defaultID, "home"])
    try await store.renameTodoList("home", to: "House")
    try await store.renameTodoList(TodoList.defaultID, to: "Errands")
    #expect(try await store.todoLists().map(\.name) == ["Errands", "House"])
    try await store.deleteTodoList("home")
    #expect(try await store.todoLists().map(\.id) == [TodoList.defaultID])
    // Its to-dos moved to Keeper's own list, unchanged otherwise.
    var moved = TodoSeed.manual
    moved.listID = TodoList.defaultID
    #expect(try await store.todo("m1") == moved)
    await #expect(throws: TodoDefaultListKept.self) { try await store.deleteTodoList(TodoList.defaultID) }
    await #expect(throws: TodoNotFound(id: "home")) { try await store.moveTodo("a1", toList: "home", at: storeDate(700)) }
    var orphan = TodoSeed.newManual
    orphan.listID = "home"
    await #expect(throws: TodoNotFound(id: "home")) { try await store.addTodo(orphan) }
    await #expect(throws: TodoNotFound(id: "nope")) { try await store.setTodoState("nope", to: .done, at: storeDate(700)) }
}

@Test func doneAndUndoneAreKept() async throws {
    let store = try await todoStore(try storeTemporaryDirectory())
    try await store.setTodoState("a1", to: .done, at: storeDate(600))
    try await store.storeTodoChunk(TodoSeed.chunk1Again, makeID: TodoSeed.ids(), stillCurrent: { true })
    #expect(try await store.todo("a1")?.state == .done)
    try await store.setTodoState("a1", to: .accepted, at: storeDate(610))
    #expect(try await store.todo("a1")?.state == .accepted)
    #expect(try await store.todo("a1")?.updated == storeDate(610))
}

// MARK: A locked iPhone

/// SQLite result codes, as numbers: PendantAssistant's boundary test keeps `import SQLite3` in the store's own files.
enum SQLiteCode {
    static let perm: Int32 = 3, busy: Int32 = 5, ioerr: Int32 = 10, corrupt: Int32 = 11, cantopen: Int32 = 14, auth: Int32 = 23
    static let notadb: Int32 = 26
    /// SQLITE_IOERR_READ, an extended code: IOERR | (1 << 8).
    static let ioerrRead: Int32 = 266
}

/// SQLite results a protected file gives while the iPhone is locked, or a busy file: none is damage.
let lockedResults: [(Int32, String)] = [
    (SQLiteCode.cantopen, "CANTOPEN"), (SQLiteCode.ioerr, "IOERR"), (SQLiteCode.ioerrRead, "IOERR_READ"), (SQLiteCode.auth, "AUTH"),
    (SQLiteCode.perm, "PERM"), (SQLiteCode.busy, "BUSY"),
]

@Test func onlyNotADatabaseOrDamageClassifiesAFileAsUnusable() {
    for (code, name) in lockedResults {
        #expect(AssistantStore.classify(StoreSQLiteFailure(detail: name, code: code)) == nil, "\(name)")
    }
    #expect(AssistantStore.classify(StoreSQLiteFailure(detail: "NOTADB", code: SQLiteCode.notadb)) == .unusable)
    #expect(AssistantStore.classify(StoreSQLiteFailure(detail: "CORRUPT", code: SQLiteCode.corrupt)) == .unusable)
    // An extended code is judged by its primary code.
    #expect(AssistantStore.classify(StoreSQLiteFailure(detail: "CORRUPT_INDEX", code: SQLiteCode.corrupt | (3 << 8))) == .unusable)
}

@Test(arguments: lockedResults.map(\.0))
func aLockedFileReadsAsUnavailableAndIsKept(_ code: Int32) async throws {
    let support = try storeTemporaryDirectory()
    let seeded = try await todoStore(support)
    let before = try await snapshot(of: seeded)
    await seeded.close()
    let bytes = try Data(contentsOf: storeFile(support))

    let store = AssistantStore(support: support)
    await store.setStateReadFailure(code)
    do {
        try await store.open()
        Issue.record("a locked file opened")
    } catch let error as AssistantStoreError {
        guard case .unavailable = error else {
            Issue.record("a locked file read as \(error)")
            return
        }
    }
    await #expect(throws: AssistantStoreError.self) { _ = try await store.todos() }
    // Nothing set aside, nothing written: the same file, byte for byte.
    #expect(try FileManager.default.contentsOfDirectory(atPath: storeLibrary(support).path) == [AssistantStore.fileName])
    #expect(try Data(contentsOf: storeFile(support)) == bytes)
    // Unlocked, everything is there.
    await store.setStateReadFailure(nil)
    #expect(try await snapshot(of: store) == before)
}

/// Clock minutes and elapsed time are not invoice or device identifiers.
@Test func timesDoNotBecomeIdentifiersInCompoundReminders() {
    for text in [
        "I need to turn off the lights at 3:30 pm and turn on the alarm at 5:30 pm",
        "Check in at 3:15 and check out at 5:00",
        "I need to call Alice in 15 minutes",
        "Tengo que llamar a Alice en 2 horas",
    ] {
        #expect(!TodoDedupe.key(text).contains("#"), "\(text)")
    }
    let key = TodoDedupe.key("Turn off heater 101 at 3:30 and turn on heater 102 at 5:30")
    #expect(key.contains("#101") && key.contains("#102"))
    #expect(!key.contains("#30"))
}

@Test(arguments: ["both", "mixed", "partial", "other"])
func aCombinedReminderUsesAllDecisionsFromItsPassage(_ mode: String) async throws {
    let store = AssistantStore(support: try storeTemporaryDirectory(), now: { storeDate(0) })
    func item(_ text: String, at ordinal: Int = 1) -> TodoCandidate {
        TodoCandidate(text: text, due: nil, sources: [TodoSeed.source(TodoSeed.recording1, ordinal, text)])
    }
    let lights = item("Turn off the lights")
    let alarm = item("Turn on the alarm", at: mode == "other" ? 8 : 1)
    let both = item("I need to turn off the lights and turn on the alarm")
    try await store.storeTodoChunk(TodoSeed.chunk("a", [lights], made: 510), makeID: TodoSeed.ids(["l"]), stillCurrent: { true })
    try await store.deleteTodo("l", at: storeDate(511))
    if mode != "partial" {
        try await store.storeTodoChunk(TodoSeed.chunk("b", [alarm], made: 512), makeID: TodoSeed.ids(["s"]), stillCurrent: { true })
        if mode != "mixed" { try await store.setTodoState("s", to: .accepted, at: storeDate(513)) }
    }
    let fallback = TodoSeed.chunk("c", [both], made: 514)
    let added = try await store.storeTodoChunk(fallback, makeID: TodoSeed.ids(["combined"]), stillCurrent: { true })
    #expect(added == (mode == "both" || mode == "mixed" ? 0 : 1))
    try await store.beginTodoDay(TodoSeed.day, keeping: ["c"], stillCurrent: { true })
    let remaining = try await store.todoChunks(onDay: TodoSeed.day)
    #expect((remaining["c"] == nil) == (mode == "mixed"))
    if mode == "mixed" {
        #expect(try await store.storeTodoChunk(fallback, makeID: TodoSeed.ids(["new"]), stillCurrent: { true }) == 1)
    }
    await store.close()
}
#endif
