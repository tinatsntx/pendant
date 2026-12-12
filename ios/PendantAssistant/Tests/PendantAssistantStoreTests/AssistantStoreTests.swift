#if canImport(SQLite3)
import Foundation
import PendantAssistant
@testable import PendantAssistantStore
import PendantModels
import Testing

// Phase 3b-1: `Assistant Library/assistant.sqlite3`, Ask's chats, answers, citations and stars. Chats and
// stars survive a relaunch; deleting a chat removes its messages and citations; a damaged or newer file is
// set aside, never deleted; the file is backed up and never followed through a link. The fault harness
// (`AssistantStoreFaultTests.swift`) covers every write step. Synthetic data only. macOS (SQLite3).

/// A new folder at its real path (the temporary folder is behind `/var`, a link), so tests can open the
/// store's files directly.
func storeTemporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "ask-store-" + UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let real = try #require(realpath(root.path, nil))
    defer { free(real) }
    return URL(fileURLWithPath: String(cString: real), isDirectory: true)
}

func storeDate(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

func storeLibrary(_ support: URL) -> URL { support.appending(path: AssistantLibrary.folderName, directoryHint: .isDirectory) }

func storeFile(_ support: URL) -> URL { storeLibrary(support).appending(path: AssistantStore.fileName) }

func storeCitation(_ number: Int, _ recording: String, quote: String) -> AskCitation {
    AskCitation(number: number, recordingID: recording, ordinal: number, startOffset: Double(number) * 10,
                endOffset: Double(number) * 10 + 9, date: storeDate(Double(number)), quote: quote,
                passageHash: "hash-\(recording)-\(number)", recordingRevision: number == 1 ? nil : "rev-\(number)",
                sourceVersion: "v\(number)")
}

let storeDestination = AskDestination(locality: .onDevice, model: ModelRef(provider: "apple", model: "system"),
                                      modelName: "Apple on-device model")

/// Everything the store shows: its chats newest first, every turn with its answer, every star, and from
/// version 2 every to-do list, to-do, pulled chunk and pulled day.
struct StoreSnapshot: Equatable, CustomStringConvertible {
    var chats: [AskChat]
    var turns: [AskTurn]
    var stars: [StarredPassage]
    var lists: [TodoList] = [StoreSnapshot.keepersList]
    var todos: [Todo] = []
    var chunks: [String: [String: String]] = [:]
    var days: [TodoDayRecord] = []
    var schedules: [RecapSchedule] = []
    var entries: [RecapEntry] = []
    var deletedRuns: [String: Set<String>] = [:]

    /// Keeper's own list, which every opened store has.
    static let keepersList = TodoList(id: TodoList.defaultID, name: TodoList.defaultName, position: 0,
                                      created: Date(timeIntervalSinceReferenceDate: 0))
    /// A store with nothing written: only Keeper's own list.
    static let empty = StoreSnapshot(chats: [], turns: [], stars: [])

    var description: String {
        "chats \(chats.map(\.id)), turns \(turns.map { "\($0.id):\($0.answer?.text ?? "-")" }), stars \(stars.map(\.recordingID)), "
            + "lists \(lists.map(\.name)), todos \(todos.map { "\($0.id):\($0.state.rawValue):\($0.text)" }), chunks \(chunks), "
            + "days \(days.map(\.day)), schedules \(schedules.map(\.id)), entries \(entries.map { "\($0.id):\($0.state.rawValue)" })"
    }
}

/// Days whose pulled chunks a snapshot reads.
let snapshotDays = ["2026-12-01", "2026-12-02", "2026-12-03"]

func snapshot(of store: AssistantStore) async throws -> StoreSnapshot {
    let chats = try await store.chats()
    var turns: [AskTurn] = []
    for chat in chats { turns += try await store.turns(inChat: chat.id) }
    var chunks: [String: [String: String]] = [:]
    for day in snapshotDays {
        let found = try await store.todoChunks(onDay: day)
        if !found.isEmpty { chunks[day] = found }
    }
    return StoreSnapshot(chats: chats, turns: turns, stars: try await store.stars(), lists: try await store.todoLists(),
                         todos: try await store.todos(), chunks: chunks, days: try await store.todoDays(),
                         schedules: try await store.recapSchedules(), entries: try await store.recapEntries(),
                         deletedRuns: try await store.deletedRecapRuns())
}

/// A relaunch: a new store over the same folder.
func snapshot(_ support: URL) async throws -> StoreSnapshot { try await snapshot(of: AssistantStore(support: support)) }

enum StoreSeed {
    static let chat1 = AskChat(id: "chat-1", title: "Lantern budget", created: storeDate(100), updated: storeDate(100))
    static let chat2 = AskChat(id: "chat-2", title: "Kite colour", created: storeDate(200), updated: storeDate(200))
    static let question1 = AskTurn(id: "q1", chatID: "chat-1", position: 0, question: "What is the lantern budget?",
                                   scope: AskScope(dates: .last30Days), asked: storeDate(100))
    static let answer1 = AskAnswer(id: "a1", text: "Ninety [1], then one hundred [2].", kind: .model, state: .complete,
                                   citations: [storeCitation(1, "dev:1:e1:10:0", quote: "lantern budget is ninety"),
                                               storeCitation(2, "dev:1:e1:20:0", quote: "raised the lantern budget")],
                                   notices: [.searchIncomplete], destination: storeDestination,
                                   sources: ["dev:1:e1:10:0", "dev:1:e1:20:0"],
                                   provenance: ["dev:1:e1:10:0": [AskSourceProvenance(revision: "10:12:3", version: "v1",
                                                                                      span: DateInterval(start: storeDate(1), duration: 60)),
                                                                  AskSourceProvenance(revision: "10:15:6", version: "v0", span: nil)],
                                                "dev:1:e1:20:0": [AskSourceProvenance(revision: nil, version: "v2", span: nil,
                                                                                      untrusted: true)]],
                                   answered: storeDate(110))
    static let question2 = AskTurn(id: "q2", chatID: "chat-1", position: 1, question: "And who set it?",
                                   scope: AskScope(dates: .custom(from: "2026-11-01", through: "2026-11-30"), person: "Rowan"),
                                   asked: storeDate(120))
    static let question3 = AskTurn(id: "q3", chatID: "chat-2", position: 0, question: "Summarize the advice I got",
                                   scope: AskScope(), searchText: "advice suggest", asked: storeDate(200))
    static let answer3 = AskAnswer(id: "a3", text: AskWording.noModel("Needs iOS 26 or later"), kind: .noModel("Needs iOS 26 or later"),
                                   state: .complete, notices: [.marksUnavailable("Still checking.")],
                                   results: [AskSearchResult(recordingID: "dev:1:e1:30:0", offset: 30, date: storeDate(3),
                                                             text: "Try the early ferry.")],
                                   answered: storeDate(210))
    static let star1 = StarredPassage(recordingID: "dev:1:e1:10:0", offset: 10, endOffset: 19, ordinal: 1, passageHash: "hash-1",
                                      date: storeDate(1), created: storeDate(300))
    static let star2 = StarredPassage(recordingID: "dev:1:e1:20:0", offset: 20, endOffset: 29, ordinal: 2, passageHash: "hash-2",
                                      date: storeDate(2), created: storeDate(310))

    /// Two chats: one with an answered and an unanswered question, one answered without a model; two stars.
    static func fill(_ store: AssistantStore) async throws {
        try await store.addQuestion(question1, newChat: chat1)
        try await store.saveAnswer(answer1, forTurn: "q1")
        try await store.addQuestion(question2, newChat: nil)
        try await store.addQuestion(question3, newChat: chat2)
        try await store.saveAnswer(answer3, forTurn: "q3")
        try await store.star(star1)
        try await store.star(star2)
    }
}

// MARK: Schema

@Test func aNewStoreIsCreatedAtTheCurrentVersionWithItsTables() async throws {
    let support = try storeTemporaryDirectory().appending(path: "support", directoryHint: .isDirectory)
    let store = AssistantStore(support: support)
    #expect(try await store.chats().isEmpty)
    #expect(store.url.lastPathComponent == "assistant.sqlite3")
    #expect(store.directory.lastPathComponent == "Assistant Library")
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var version: Int64 = -1
    try db.query("PRAGMA user_version") { version = $0.integer(0) }
    #expect(version == Int64(AssistantStore.schemaVersion))
    var tables: Set<String> = []
    try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert($0.text(0)) }
    #expect(tables == AssistantStore.requiredTables[AssistantStore.schemaVersion])
    #expect(AssistantStore.requiredTables[1] == ["chats", "messages", "citations", "stars"])
    var journal = ""
    try db.query("PRAGMA journal_mode") { journal = $0.text(0) }
    #expect(journal == "delete", "a rollback journal, so a kill mid-write is rolled back")
    #expect(try FileManager.default.contentsOfDirectory(atPath: storeLibrary(support).path) == ["assistant.sqlite3"])
}

// MARK: Relaunch

@Test func chatsAnswersCitationsAndStarsSurviveARelaunch() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    let written = try await snapshot(of: store)
    await store.close()

    let relaunched = try await snapshot(support)
    #expect(relaunched == written)
    #expect(relaunched.chats.map(\.id) == ["chat-2", "chat-1"])
    let first = try #require(relaunched.turns.first { $0.id == "q1" })
    #expect(first.answer == StoreSeed.answer1)
    #expect(first.answer?.citations.map(\.link) == [PassageLink(recordingID: "dev:1:e1:10:0", offset: 10),
                                                    PassageLink(recordingID: "dev:1:e1:20:0", offset: 20)])
    #expect(relaunched.turns.first { $0.id == "q2" } == StoreSeed.question2)
    #expect(relaunched.turns.first { $0.id == "q3" }?.answer == StoreSeed.answer3)
    #expect(relaunched.turns.first { $0.id == "q3" }?.searchText == "advice suggest")
    #expect(relaunched.stars == [StoreSeed.star2, StoreSeed.star1])
    // The chat moved forward with its last answer.
    #expect(relaunched.chats.first { $0.id == "chat-1" }?.updated == storeDate(120))
}

@Test func retryReplacesTheAnswerAndItsCitations() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    let again = AskAnswer(id: "a1-retry", text: "Ninety [1].", kind: .model, state: .stopped,
                          citations: [storeCitation(1, "dev:1:e1:10:0", quote: "ninety")], destination: storeDestination,
                          sources: ["dev:1:e1:10:0"], answered: storeDate(400))
    try await store.saveAnswer(again, forTurn: "q1")
    #expect(try await store.turn("q1")?.answer == again)
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var counts: [String] = []
    try db.query("SELECT message_id FROM citations ORDER BY message_id, position") { counts.append($0.text(0)) }
    #expect(counts == ["a1-retry"])
    #expect(try await store.turns(inChat: "chat-1").count == 2)
    await #expect(throws: AskHistoryNotFound.self) { try await store.saveAnswer(again, forTurn: "missing") }
    await #expect(throws: AskHistoryNotFound.self) {
        try await store.addQuestion(AskTurn(id: "q9", chatID: "no-chat", position: 0, question: "x", scope: AskScope(),
                                            asked: storeDate(0)), newChat: nil)
    }
}

// MARK: Deleting

@Test func deletingAChatRemovesItsMessagesAndCitationsAndOverwritesTheirText() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    let secret = "SYNTHETIC-DELETED-WORDS-" + String(repeating: "lantern ", count: 20)
    try await store.addQuestion(AskTurn(id: "q4", chatID: "chat-1", position: 2, question: secret, scope: AskScope(),
                                        asked: storeDate(130)), newChat: nil)
    try await store.saveAnswer(AskAnswer(id: "a4", text: secret, kind: .model, state: .complete,
                                         citations: [storeCitation(3, "dev:1:e1:40:0", quote: secret)],
                                         answered: storeDate(131)), forTurn: "q4")
    #expect(try Data(contentsOf: storeFile(support)).range(of: Data(secret.utf8)) != nil)

    try await store.deleteChat("chat-1")
    #expect(try await store.chats().map(\.id) == ["chat-2"])
    #expect(try await store.turns(inChat: "chat-1").isEmpty)
    #expect(try await store.turn("q1") == nil)
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var rows: [String] = []
    try db.query("SELECT chat_id FROM messages") { rows.append($0.text(0)) }
    #expect(rows == ["chat-2", "chat-2"])
    var citations = 0
    try db.query("SELECT count(*) FROM citations") { citations = Int($0.integer(0)) }
    #expect(citations == 0)
    // `secure_delete` is on for the store's connection: the deleted text is not left in the file.
    #expect(try Data(contentsOf: storeFile(support)).range(of: Data(secret.utf8)) == nil)
    // The stars are owner input of their own and stay.
    #expect(try await store.stars().count == 2)
}

@Test func unstarRemovesOnlyThatStarAndStarringTwiceKeepsOne() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    var again = StoreSeed.star1
    again.created = storeDate(500)
    try await store.star(again)
    #expect(try await store.stars() == [again, StoreSeed.star2])
    try await store.unstar(recordingID: "dev:1:e1:10:0", offset: 10)
    #expect(try await store.stars() == [StoreSeed.star2])
    try await store.unstar(recordingID: "dev:1:e1:10:0", offset: 10)
    #expect(try await store.stars() == [StoreSeed.star2])
}

/// Review round 2 of PR #60, H3: a star tap reads and flips the star in one write, so it survives a relaunch and
/// two taps at once leave the star as it was.
@Test func toggleStarFlipsInOneWriteAndTwoTapsCancelOut() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    #expect(try await store.toggleStar(StoreSeed.star1) == false)
    #expect(try await store.stars() == [StoreSeed.star2])
    #expect(try await store.toggleStar(StoreSeed.star1))
    #expect(try await AssistantStore(support: support).stars() == [StoreSeed.star2, StoreSeed.star1])

    for startsStarred in [true, false] {
        async let one = store.toggleStar(StoreSeed.star1)
        async let two = store.toggleStar(StoreSeed.star1)
        let taps = try await [one, two]
        #expect(Set(taps) == [true, false])
        #expect(try await store.stars().contains(StoreSeed.star1) == startsStarred)
        if !startsStarred { break }
        try await store.unstar(recordingID: StoreSeed.star1.recordingID, offset: StoreSeed.star1.offset)
    }
}

// MARK: Never deleted

@Test func aDamagedFileIsSetAsideNotDeleted() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    await store.close()
    let damaged = Data(String(repeating: "not a database, synthetic bytes. ", count: 200).utf8)
    try damaged.write(to: storeFile(support))

    let reopened = AssistantStore(support: support, now: { storeDate(0) })
    #expect(try await reopened.chats().isEmpty)
    let names = await reopened.setAside
    #expect(names.count == 1)
    let aside = storeLibrary(support).appending(path: try #require(names.first))
    #expect(try Data(contentsOf: aside) == damaged)
    #expect(names.first?.hasPrefix("assistant-set-aside-") == true && names.first?.hasSuffix(".sqlite3") == true)
    // A new, working store took its place.
    try await reopened.addQuestion(StoreSeed.question1, newChat: StoreSeed.chat1)
    await reopened.close()
    #expect(try await snapshot(support).chats == [StoreSeed.chat1])
}

@Test func aFileFromANewerVersionIsSetAsideNotDeleted() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    try await store.executeForTests("PRAGMA user_version = \(AssistantStore.schemaVersion + 1)")
    await store.close()
    let newer = try Data(contentsOf: storeFile(support))

    let reopened = AssistantStore(support: support, now: { storeDate(0) })
    #expect(try await reopened.chats().isEmpty)
    let names = await reopened.setAside
    let aside = storeLibrary(support).appending(path: try #require(names.first))
    #expect(try Data(contentsOf: aside) == newer)
    let db = try StoreDatabase(url: aside, create: false)
    var version: Int64 = 0
    try db.query("PRAGMA user_version") { version = $0.integer(0) }
    #expect(version == Int64(AssistantStore.schemaVersion + 1))
}

@Test func anEmptyFileStartsANewStore() async throws {
    let support = try storeTemporaryDirectory()
    try FileManager.default.createDirectory(at: storeLibrary(support), withIntermediateDirectories: true)
    try Data().write(to: storeFile(support))
    let store = AssistantStore(support: support)
    #expect(try await store.chats().isEmpty)
    #expect(await store.setAside.isEmpty)
}

// MARK: Backup and links

@Test func theStoreIsBackedUp() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    for url in [storeLibrary(support), storeFile(support)] {
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == false, "\(url.lastPathComponent) is excluded from backup")
    }
}

@Test func aLinkInPlaceOfTheFolderOrTheFileIsRefused() async throws {
    let root = try storeTemporaryDirectory()
    let elsewhere = root.appending(path: "elsewhere", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)

    // The folder is a link.
    let linkedFolder = root.appending(path: "folder-link", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: linkedFolder, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: storeLibrary(linkedFolder), withDestinationURL: elsewhere)
    await #expect(throws: AssistantStoreError.self) { try await AssistantStore(support: linkedFolder).open() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)

    // The file is a link.
    let linkedFile = root.appending(path: "file-link", directoryHint: .isDirectory)
    let real = elsewhere.appending(path: "real.sqlite3")
    try Data().write(to: real)
    try FileManager.default.createDirectory(at: storeLibrary(linkedFile), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: storeFile(linkedFile), withDestinationURL: real)
    await #expect(throws: AssistantStoreError.self) { try await AssistantStore(support: linkedFile).open() }
    #expect(try Data(contentsOf: real).isEmpty)

    // The file has a second hard link.
    let hardLinked = root.appending(path: "hard-link", directoryHint: .isDirectory)
    let seeded = AssistantStore(support: hardLinked)
    try await seeded.open()
    await seeded.close()
    try FileManager.default.linkItem(at: storeFile(hardLinked), to: elsewhere.appending(path: "second-name.sqlite3"))
    await #expect(throws: AssistantStoreError.self) { try await AssistantStore(support: hardLinked).open() }

    // The store's own path through a link (the support folder named by a link) is resolved, then opened.
    let target = root.appending(path: "support-real", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let alias = root.appending(path: "alias", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
    let throughAlias = AssistantStore(support: alias)
    try await throughAlias.addQuestion(StoreSeed.question1, newChat: StoreSeed.chat1)
    #expect(try await throughAlias.chats() == [StoreSeed.chat1])
    #expect(FileManager.default.fileExists(atPath: storeFile(target).path))
}

/// Review round 1 of PR #58, B2: a set-aside name whose journal name is already taken (a retry in the same
/// second) is not reused; the next free name is, and the file already there is left alone.
@Test func aSetAsideNameTakenByAJournalIsNotReused() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    await store.close()
    let damaged = Data(String(repeating: "not a database, synthetic bytes. ", count: 200).utf8)
    try damaged.write(to: storeFile(support))
    let leftover = Data([0]) + Data("synthetic leftover journal".utf8)
    try leftover.write(to: storeLibrary(support).appending(path: "assistant.sqlite3-journal"))
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd'T'HHmmss"
    let stamp = formatter.string(from: storeDate(0))
    let occupied = Data("synthetic file already there".utf8)
    let taken = storeLibrary(support).appending(path: "assistant-set-aside-\(stamp).sqlite3-journal")
    try occupied.write(to: taken)

    let reopened = AssistantStore(support: support, now: { storeDate(0) })
    let chats = try? await reopened.chats()
    #expect(chats == [], "the store did not open")
    #expect(await reopened.setAside == ["assistant-set-aside-\(stamp)-2.sqlite3"])
    #expect(try Data(contentsOf: taken) == occupied)
    let aside = storeLibrary(support).appending(path: "assistant-set-aside-\(stamp)-2.sqlite3")
    #expect((try? Data(contentsOf: aside)) == damaged)
    let asideJournal = storeLibrary(support).appending(path: "assistant-set-aside-\(stamp)-2.sqlite3-journal")
    #expect((try? Data(contentsOf: asideJournal)) == leftover)
}

/// Two follow-ups stored at once in one chat get their own positions, allocated in each question's own write
/// (codex review of PR #58, P2); a duplicate position is refused by the schema too.
@Test func concurrentQuestionsInOneChatGetTheirOwnPositions() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    let first = AskTurn(id: "q5", chatID: "chat-1", position: 2, question: "First at once?", scope: AskScope(), asked: storeDate(500))
    let second = AskTurn(id: "q6", chatID: "chat-1", position: 2, question: "Second at once?", scope: AskScope(), asked: storeDate(501))
    async let a = store.addQuestion(first, newChat: nil)
    async let b = store.addQuestion(second, newChat: nil)
    let stored = try await [a, b]
    #expect(Set(stored.map(\.position)) == [2, 3])
    #expect(try await store.turns(inChat: "chat-1").map(\.position) == [0, 1, 2, 3])
    // A new chat's first question is at 0, whatever position it was given.
    let opened = try await store.addQuestion(AskTurn(id: "q7", chatID: "chat-7", position: 9, question: "New?", scope: AskScope(),
                                                     asked: storeDate(600)),
                                             newChat: AskChat(id: "chat-7", title: "New", created: storeDate(600), updated: storeDate(600)))
    #expect(opened.position == 0)
    await #expect(throws: (any Error).self) {
        try await store.executeForTests("""
            INSERT INTO messages (id, chat_id, position, role, text, created) VALUES ('dup', 'chat-1', 0, 'question', 'x', 0)
            """)
    }
}

/// Fails the first checkpoint it sees, then passes every later one.
final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false
    func check(_ step: String) throws {
        try lock.withLock {
            guard !failed else { return }
            failed = true
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// B3 (review round 1 of PR #58): a write fails and so does its ROLLBACK. The store drops that connection,
/// so its open transaction is rolled back on close: the failed write never shows, and the next write runs
/// on a new connection instead of failing inside the old transaction.
@Test func aFailedRollbackDropsTheConnection() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    let before = try await snapshot(of: store)
    let fault = FailOnce()
    await store.setCheckpoint { try fault.check($0) }
    await store.setFailsRollback(true)
    let failed = AskTurn(id: "q5", chatID: "chat-1", position: 2, question: "Never stored?", scope: AskScope(), asked: storeDate(500))
    await #expect(throws: (any Error).self) { try await store.addQuestion(failed, newChat: nil) }
    await store.setFailsRollback(false)
    #expect(try await snapshot(of: store) == before)
    let next = AskTurn(id: "q6", chatID: "chat-1", position: 2, question: "Stored?", scope: AskScope(), asked: storeDate(501))
    let stored = try await store.addQuestion(next, newChat: nil)
    #expect(stored.position == 2)
    #expect(try await store.turns(inChat: "chat-1").map(\.id) == ["q1", "q2", "q6"])
    #expect(try await snapshot(support).turns.map(\.id).contains("q5") == false)
}

/// B4 (review round 1 of PR #58): a file's tables are checked against its own schema version, so a later
/// version's new table is never required of an older file, and a version's own tables always are.
@Test func requiredTablesFollowTheFilesOwnVersion() throws {
    let first: Set<String> = ["chats", "messages", "citations", "stars"]
    let second = first.union(["folders"])
    let required = [1: first, 2: second]
    #expect(AssistantStore.verdict(version: 1, tables: first, required: required, newest: 2) == .older(1))
    #expect(AssistantStore.verdict(version: 2, tables: first, required: required, newest: 2) == .unusable)
    #expect(AssistantStore.verdict(version: 2, tables: second, required: required, newest: 2) == .current)
    #expect(AssistantStore.verdict(version: 1, tables: first.subtracting(["stars"]), required: required, newest: 2) == .unusable)
    #expect(AssistantStore.verdict(version: 3, tables: second, required: required, newest: 2) == .unusable)
    #expect(AssistantStore.verdict(version: 0, tables: [], required: required, newest: 2) == .empty)
    #expect(AssistantStore.verdict(version: 0, tables: first, required: required, newest: 2) == .unusable)
    // This build's table list covers every version it can write, and an older version's file is upgraded.
    let current = try #require(AssistantStore.requiredTables[AssistantStore.schemaVersion])
    #expect(AssistantStore.verdict(version: Int64(AssistantStore.schemaVersion), tables: current) == .current)
    #expect(AssistantStore.verdict(version: 1, tables: first) == .older(1))
    #expect(AssistantStore.verdict(version: Int64(AssistantStore.schemaVersion), tables: first) == .unusable)
    #expect(AssistantStore.requiredTables.keys.sorted() == Array(1...AssistantStore.schemaVersion))
}

@Test func storeErrorsReadAsKeeperSentences() {
    #expect(AssistantStoreError.full.errorDescription?.contains("out of space") == true)
    #expect(AskWording.notSaved(AssistantStoreError.full).hasPrefix("Not saved to your Ask history: "))
}
#endif
