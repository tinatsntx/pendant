#if canImport(SQLite3)
import Foundation
import PendantAssistant
@testable import PendantAssistantStore
import PendantModels
import Testing

// Phase 3b-1: Ask's history survives a full disk and a kill at every write step, with the Phase 0 fault
// harness pattern (PendantTranscripts' `StoreFaultTests`). Each case seeds a store, runs one operation
// with a fault injected at one checkpoint (a step that changes a file), and checks that the store shows
// exactly what it held before or exactly what the operation writes, never part of it: while the disk is
// still full, and after a relaunch (a new store over the folder, or over the copy a kill left). After the
// relaunch the operation runs again and succeeds. Nothing is ever deleted. Synthetic data only.

/// A simulated kill: the folder was copied as it stood at this step, as a killed process leaves it.
struct SimulatedKill: Error {}

enum InjectedFault: String, Sendable {
    /// ENOSPC at the step and every later one, until the disk is freed.
    case fullDisk
    /// The folder is copied at the step, and every later step stops.
    case kill
}

/// Counts the store's checkpoints and injects the fault at the chosen one.
final class FaultPlan: @unchecked Sendable {
    private let lock = NSLock()
    private let target: Int?
    private let fault: InjectedFault
    private let library: URL
    private let killedCopy: URL
    private var count = 0
    private var tripped = false
    private var freed = false
    private var recorded: [String] = []
    private var trippedAt: String?

    init(target: Int?, fault: InjectedFault, library: URL, killedCopy: URL) {
        self.target = target
        self.fault = fault
        self.library = library
        self.killedCopy = killedCopy
    }

    var steps: [String] { lock.withLock { recorded } }
    var firedStep: String? { lock.withLock { trippedAt } }

    func check(_ step: String) throws {
        try lock.withLock {
            defer { count += 1 }
            recorded.append(step)
            guard !freed else { return }
            if tripped { throw injected }
            guard count == target else { return }
            tripped = true
            trippedAt = step
            if fault == .kill { try FileManager.default.copyItem(at: library, to: killedCopy) }
            throw injected
        }
    }

    /// The disk has room again.
    func free() { lock.withLock { freed = true } }

    private var injected: any Error {
        if fault == .fullDisk { return POSIXError(.ENOSPC) }
        return SimulatedKill()
    }
}

enum StoreOperation: String, CaseIterable, Sendable {
    /// The first question ever: the folder, the file and the schema are created.
    case firstQuestion
    case followUp
    case answer
    case retryAnswer
    case deleteChat
    case star
    case unstar
    /// A star tap on a passage not starred: the star is stored (review round 2 of PR #60, H3).
    case toggleStarOn
    /// A star tap on a starred passage: the star is removed.
    case toggleStarOff
    /// The file is damaged (with a leftover file beside it): it is set aside and a new store started.
    case setAsideDamaged
    /// The file comes from a newer Keeper: it is set aside and a new store started.
    case setAsideNewer
    /// Phase 4a-1: a genuine version 1 file (no to-do tables) is upgraded to version 2 when it opens, then the
    /// owner's first to-do is stored.
    case migrateFromV1
    /// A charging run starts a changed day: stale chunks' undecided suggestions go.
    case todoBeginDay
    /// A charging run stores a new chunk's suggestions.
    case todoChunk
    /// A charging run stores a chunk again: its undecided suggestions are replaced, decided ones stay.
    case todoChunkAgain
    /// A charging run marks a day pulled whole.
    case todoFinishDay
    /// A Private mark removes undecided suggestions from a now-Private recording.
    case todoPurge
    case todoAdd
    case todoAccept
    case todoEdit
    case todoDue
    case todoMove
    case todoDeleteManual
    /// A pulled to-do deleted: a dismissed marker with no text stays.
    case todoDeleteExtracted
    case listCreate
    case listRename
    /// A list deleted: its to-dos move to Keeper's own list.
    case listDelete
    /// Phase 4b-1: a genuine version 2 file (no recap tables) is upgraded to version 3 when it opens, then the
    /// owner's first schedule is stored.
    case migrateFromV2
    case recapScheduleSave
    case recapScheduleUpdate
    case recapScheduleDelete
    /// A run's first entry.
    case recapEntryAdd
    /// The same run again (a late transcript): the entry is updated in place.
    case recapEntryUpdate
    case recapEntryDelete
    case recapAnnounce
    /// A Private mark removes the parts of entries drawn from a now-Private recording.
    case recapPurge

    static let newChat = AskChat(id: "chat-9", title: "Canoe", created: storeDate(900), updated: storeDate(900))
    static let newQuestion = AskTurn(id: "q9", chatID: "chat-9", position: 0, question: "What colour is the canoe?",
                                     scope: AskScope(dates: .last7Days), asked: storeDate(900))
    static let followUpQuestion = AskTurn(id: "q4", chatID: "chat-1", position: 2, question: "And next month?",
                                          scope: AskScope(), asked: storeDate(400))
    static let newAnswer = AskAnswer(id: "a2", text: "Rowan set it [1].", kind: .model, state: .complete,
                                     citations: [storeCitation(1, "dev:1:e1:50:0", quote: "Rowan set the budget")],
                                     destination: storeDestination, sources: ["dev:1:e1:50:0"], answered: storeDate(410))
    static let retried = AskAnswer(id: "a1-again", text: "One hundred [1], [2].", kind: .model, state: .stopped,
                                   citations: [storeCitation(1, "dev:1:e1:10:0", quote: "one hundred"),
                                               storeCitation(2, "dev:1:e1:60:0", quote: "again")],
                                   notices: [.notGrounded], destination: storeDestination,
                                   sources: ["dev:1:e1:10:0", "dev:1:e1:60:0"], answered: storeDate(420))
    static let newStar = StarredPassage(recordingID: "dev:1:e1:70:0", offset: 70, endOffset: 79, ordinal: 7, passageHash: "hash-7",
                                        date: storeDate(7), created: storeDate(430))
    static let damagedBytes = Data(String(repeating: "synthetic damaged bytes, not a database. ", count: 100).utf8)
    /// A leftover journal SQLite does not play back (its first byte is zero), so it stays for the store to set aside.
    static let leftoverBytes = Data([0]) + Data(String(repeating: "synthetic leftover beside it. ", count: 20).utf8)

    /// The folder as the operation finds it.
    func seed(_ support: URL) async throws {
        guard self != .firstQuestion else { return }
        let store = AssistantStore(support: support, now: { storeDate(0) })
        try await StoreSeed.fill(store)
        if self == .migrateFromV1 {
            try await TodoSeed.makeVersionOne(store)
        } else if self == .migrateFromV2 {
            try await TodoSeed.fill(store)
            try await RecapSeed.makeVersionTwo(store)
        } else {
            try await TodoSeed.fill(store)
            try await RecapSeed.fill(store)
        }
        if self == .setAsideNewer { try await store.executeForTests("PRAGMA user_version = \(AssistantStore.schemaVersion + 1)") }
        await store.close()
        if self == .setAsideDamaged {
            try Self.damagedBytes.write(to: storeFile(support))
            try Self.leftoverBytes.write(to: storeLibrary(support).appending(path: AssistantStore.fileName + "-journal"))
        }
    }

    /// What the store shows before the operation, read without opening the seeded file when opening it would
    /// change it.
    func before(_ support: URL) async throws -> StoreSnapshot {
        switch self {
        case .firstQuestion, .setAsideDamaged, .setAsideNewer:
            return .empty
        case .migrateFromV1, .migrateFromV2:
            // Opening an older file upgrades it, so it is read from a copy.
            let copy = try storeTemporaryDirectory().appending(path: "support", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
            try FileManager.default.copyItem(at: support, to: copy)
            return try await snapshot(copy)
        default:
            return try await snapshot(support)
        }
    }

    func run(_ store: AssistantStore) async throws {
        switch self {
        case .firstQuestion, .setAsideDamaged, .setAsideNewer:
            try await store.addQuestion(Self.newQuestion, newChat: Self.newChat)
        case .followUp: try await store.addQuestion(Self.followUpQuestion, newChat: nil)
        case .answer: try await store.saveAnswer(Self.newAnswer, forTurn: "q2")
        case .retryAnswer: try await store.saveAnswer(Self.retried, forTurn: "q1")
        case .deleteChat: try await store.deleteChat("chat-1")
        case .star: try await store.star(Self.newStar)
        case .unstar: try await store.unstar(recordingID: "dev:1:e1:10:0", offset: 10)
        case .toggleStarOn: _ = try await store.toggleStar(Self.newStar)
        case .toggleStarOff: _ = try await store.toggleStar(StoreSeed.star1)
        case .migrateFromV1, .todoAdd: try await store.addTodo(TodoSeed.newManual)
        case .todoBeginDay: try await store.beginTodoDay(TodoSeed.day, keeping: [TodoSeed.chunk2], stillCurrent: { true })
        case .todoChunk: try await store.storeTodoChunk(TodoSeed.newChunk, makeID: TodoSeed.ids(), stillCurrent: { true })
        case .todoChunkAgain: try await store.storeTodoChunk(TodoSeed.chunk1Again, makeID: TodoSeed.ids(), stillCurrent: { true })
        case .todoFinishDay: try await store.finishTodoDay(TodoSeed.finished, stillCurrent: { true })
        case .todoPurge:
            try await store.removeUndecidedSuggestions(judged: [TodoSeed.recording1, TodoSeed.recording2], marked: [TodoSeed.recording1],
                                                       everything: false)
        case .todoAccept: try await store.setTodoState("s1", to: .accepted, at: storeDate(600))
        case .todoEdit: try await store.editTodoText("s1", to: "Bring the blue kite", at: storeDate(600))
        case .todoDue: try await store.setTodoDue("s1", to: TodoDue(day: "2026-12-05", time: "09:30"), at: storeDate(600))
        case .todoMove: try await store.moveTodo("a1", toList: "home", at: storeDate(600))
        case .todoDeleteManual: try await store.deleteTodo("m1", at: storeDate(600))
        case .todoDeleteExtracted: try await store.deleteTodo("a1", at: storeDate(600))
        case .listCreate:
            try await store.createTodoList(TodoList(id: "garden", name: "Garden", position: 2, created: storeDate(600)))
        case .listRename: try await store.renameTodoList("home", to: "House")
        case .listDelete: try await store.deleteTodoList("home")
        case .migrateFromV2, .recapScheduleSave: try await store.saveRecapSchedule(RecapSeed.newPrompt)
        case .recapScheduleUpdate: try await store.saveRecapSchedule(RecapSeed.recapRetimed)
        case .recapScheduleDelete: try await store.deleteRecapSchedule(RecapSeed.prompt.id)
        case .recapEntryAdd: try await store.storeRecapEntry(RecapSeed.nextRecap, stillCurrent: { true })
        case .recapEntryUpdate: try await store.storeRecapEntry(RecapSeed.recapAgain, stillCurrent: { true })
        case .recapEntryDelete: try await store.deleteRecapEntry(RecapSeed.answered.id)
        case .recapAnnounce: try await store.markRecapsAnnounced([RecapSeed.recapEntry.id])
        case .recapPurge: try await store.removeRecapText(marked: [RecapSeed.recording1])
        }
    }

    /// Bytes that must still be somewhere in the folder afterwards: the store never deletes a file.
    var keptBytes: [Data] {
        switch self {
        case .setAsideDamaged: [Self.damagedBytes, Self.leftoverBytes]
        default: []
        }
    }
}

struct FaultOutcome {
    var steps: [String]
    var succeeded: Bool
}

/// What the operation leaves when nothing goes wrong, on its own copy of the seed.
func afterReference(_ operation: StoreOperation) async throws -> StoreSnapshot {
    let root = try storeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    try await operation.seed(support)
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await operation.run(store)
    await store.close()
    return try await snapshot(support)
}

/// The folder holds only the store's own files, and every byte the store may not delete.
func expectOnlyStoreFiles(_ support: URL, keeping kept: [Data], _ label: Comment) throws {
    let library = storeLibrary(support)
    guard FileManager.default.fileExists(atPath: library.path) else {
        #expect(kept.isEmpty, "\(label): the folder is gone")
        return
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: library.path)
    for name in names {
        #expect(name.hasPrefix("assistant.sqlite3") || name.hasPrefix("assistant-set-aside-"), "\(label): unexpected file \(name)")
    }
    let contents = try names.map { try Data(contentsOf: library.appending(path: $0)) }
    for bytes in kept {
        #expect(contents.contains(bytes), "\(label): a set-aside file was lost")
    }
}

/// Relaunches over `support`: the store shows `before` or `after`, then the operation runs again (when it
/// had not landed) and the store shows `after`.
func expectRecovered(_ operation: StoreOperation, _ support: URL, before: StoreSnapshot, after: StoreSnapshot,
                     _ label: Comment) async throws {
    try expectOnlyStoreFiles(support, keeping: operation.keptBytes, label)
    let relaunched = AssistantStore(support: support, now: { storeDate(1) })
    let shown = try await snapshot(of: relaunched)
    #expect(shown == before || shown == after, "\(label): partial state after relaunch: \(shown)")
    if shown != after {
        try await operation.run(relaunched)
        #expect(try await snapshot(of: relaunched) == after, "\(label): the operation did not succeed after relaunch")
    }
    await relaunched.close()
    try expectOnlyStoreFiles(support, keeping: operation.keptBytes, label)
    // The relaunched file is whole at the current version, with every table: a fault in the middle of an upgrade
    // left nothing half-made for the next open to trip over.
    #expect(try tableNames(support) == AssistantStore.requiredTables[AssistantStore.schemaVersion], "\(label): tables")
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var version: Int64 = -1
    try db.query("PRAGMA user_version") { version = $0.integer(0) }
    #expect(version == Int64(AssistantStore.schemaVersion), "\(label): user_version \(version)")
}

/// One case: seed, run with the fault at checkpoint `target` (none: record the steps), check the store while
/// the disk is still full, then relaunch and check it.
func runStoreFaultCase(_ operation: StoreOperation, target: Int?, fault: InjectedFault) async throws -> FaultOutcome {
    let root = try storeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    try await operation.seed(support)
    let before = try await operation.before(support)
    let after = try await afterReference(operation)
    #expect(before != after, "\(operation.rawValue): the operation changes nothing")

    let plan = FaultPlan(target: target, fault: fault, library: support, killedCopy: killed)
    let store = AssistantStore(support: support, now: { storeDate(0) })
    await store.setCheckpoint { try plan.check($0) }
    // A kill at a commit then leaves a genuinely hot journal in the copy.
    await store.setSpillsBeforeCommit(true)
    var succeeded = true
    var failure: (any Error)?
    do { try await operation.run(store) } catch {
        succeeded = false
        failure = error
    }
    let label: Comment = "\(operation.rawValue), \(fault.rawValue) at checkpoint \(target.map { String($0) } ?? "none") (\(plan.firedStep ?? "-"))"
    guard let target else {
        #expect(failure == nil, "\(label): \(String(describing: failure))")
        #expect(try await snapshot(of: store) == after, label)
        await store.close()
        try await expectRecovered(operation, support, before: before, after: after, label)
        return FaultOutcome(steps: plan.steps, succeeded: succeeded)
    }
    #expect(plan.firedStep != nil, "\(label): checkpoint \(target) never ran")
    #expect(!succeeded, "\(label): the operation succeeded through a fault")
    switch fault {
    case .fullDisk:
        // A full disk reads as Keeper's own error, never as a crash or a half-written answer.
        #expect(failure as? AssistantStoreError == .full, "\(label): \(String(describing: failure))")
        // While the disk is still full, the store shows what it held, or can't be read yet.
        if let shown = try? await snapshot(of: store) {
            #expect(shown == before || shown == after, "\(label): partial state while full: \(shown)")
        }
        plan.free()
        await store.close()
        try await expectRecovered(operation, support, before: before, after: after, label)
    case .kill:
        #expect(failure is SimulatedKill, "\(label): \(String(describing: failure))")
        await store.close()
        try await expectRecovered(operation, killed, before: before, after: after, label)
    }
    return FaultOutcome(steps: plan.steps, succeeded: succeeded)
}

@Test(arguments: StoreOperation.allCases)
func everyAskStoreWriteStepSurvivesAFullDiskAndAKill(_ operation: StoreOperation) async throws {
    let dry = try await runStoreFaultCase(operation, target: nil, fault: .fullDisk)
    #expect(dry.succeeded, "\(operation.rawValue) failed without a fault")
    #expect(!dry.steps.isEmpty)
    for target in dry.steps.indices {
        for fault in [InjectedFault.fullDisk, .kill] {
            _ = try await runStoreFaultCase(operation, target: target, fault: fault)
        }
    }
}

/// The checkpoints cover every write the store makes.
@Test func theAskStoreHarnessSeesEveryWriteStep() async throws {
    var steps: [StoreOperation: [String]] = [:]
    for operation in StoreOperation.allCases {
        steps[operation] = try await runStoreFaultCase(operation, target: nil, fault: .fullDisk).steps
    }
    // The version 2 upgrade has a step between its tables (review of the Mac verify, T12): a fault there, inside
    // its one transaction, must leave the version 1 file whole, so the upgrade runs again cleanly on the next open.
    let start = ["assistant.create", "assistant.migrate.1.commit", "assistant.migrate.2.tables", "assistant.migrate.2.commit",
                 "assistant.migrate.3.tables", "assistant.migrate.3.commit", "assistant.question.commit"]
    #expect(steps[.firstQuestion] == ["assistant.directory.create"] + start)
    #expect(steps[.followUp] == ["assistant.question.commit"])
    #expect(steps[.answer] == ["assistant.answer.commit"])
    #expect(steps[.retryAnswer] == ["assistant.answer.commit"])
    #expect(steps[.deleteChat] == ["assistant.chat.delete.commit"])
    #expect(steps[.star] == ["assistant.star.commit"])
    #expect(steps[.unstar] == ["assistant.unstar.commit"])
    #expect(steps[.toggleStarOn] == ["assistant.star.toggle.commit"])
    #expect(steps[.toggleStarOff] == ["assistant.star.toggle.commit"])
    // A file beside the damaged one is moved first, so it is never played into the new store.
    #expect(steps[.setAsideDamaged] == ["assistant.setAside.journal", "assistant.setAside"] + start)
    #expect(steps[.setAsideNewer] == ["assistant.setAside"] + start)
    // Phase 4a-1: the upgrade of a version 1 file is one transaction of its own, then the first to-do.
    #expect(steps[.migrateFromV1] == ["assistant.migrate.2.tables", "assistant.migrate.2.commit", "assistant.migrate.3.tables",
                                      "assistant.migrate.3.commit", "assistant.todo.add.commit"])
    #expect(steps[.todoBeginDay] == ["assistant.todo.day.begin.commit"])
    #expect(steps[.todoChunk] == ["assistant.todo.chunk.commit"])
    #expect(steps[.todoChunkAgain] == ["assistant.todo.chunk.commit"])
    #expect(steps[.todoFinishDay] == ["assistant.todo.day.finish.commit"])
    #expect(steps[.todoPurge] == ["assistant.todo.purge.commit"])
    #expect(steps[.todoAdd] == ["assistant.todo.add.commit"])
    #expect(steps[.todoAccept] == ["assistant.todo.state.commit"])
    #expect(steps[.todoEdit] == ["assistant.todo.edit.commit"])
    #expect(steps[.todoDue] == ["assistant.todo.due.commit"])
    #expect(steps[.todoMove] == ["assistant.todo.move.commit"])
    #expect(steps[.todoDeleteManual] == ["assistant.todo.delete.commit"])
    #expect(steps[.todoDeleteExtracted] == ["assistant.todo.delete.commit"])
    #expect(steps[.listCreate] == ["assistant.list.create.commit"])
    #expect(steps[.listRename] == ["assistant.list.rename.commit"])
    #expect(steps[.listDelete] == ["assistant.list.delete.commit"])
    // Phase 4b-1: the version 3 upgrade is one transaction with a step between its tables, then the first schedule.
    #expect(steps[.migrateFromV2] == ["assistant.migrate.3.tables", "assistant.migrate.3.commit", "assistant.recap.schedule.save.commit"])
    #expect(steps[.recapScheduleSave] == ["assistant.recap.schedule.save.commit"])
    #expect(steps[.recapScheduleUpdate] == ["assistant.recap.schedule.save.commit"])
    #expect(steps[.recapScheduleDelete] == ["assistant.recap.schedule.delete.commit"])
    #expect(steps[.recapEntryAdd] == ["assistant.recap.entry.commit"])
    #expect(steps[.recapEntryUpdate] == ["assistant.recap.entry.commit"])
    #expect(steps[.recapEntryDelete] == ["assistant.recap.entry.delete.commit"])
    #expect(steps[.recapAnnounce] == ["assistant.recap.announce.commit"])
    #expect(steps[.recapPurge] == ["assistant.recap.purge.commit"])
}

/// A kill in the middle of an answer's transaction, with its pages already in the file, rolls back on the
/// next open: the question keeps its earlier answer and citations, whole.
@Test func aHotJournalFromAKilledAnswerIsRolledBack() async throws {
    let root = try storeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    try await StoreOperation.retryAnswer.seed(support)
    let before = try await snapshot(support)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    let plan = FaultPlan(target: 0, fault: .kill, library: support, killedCopy: killed)
    let store = AssistantStore(support: support)
    await store.setCheckpoint { try plan.check($0) }
    await store.setSpillsBeforeCommit(true)
    await #expect(throws: SimulatedKill.self) { try await StoreOperation.retryAnswer.run(store) }
    #expect(plan.firedStep == "assistant.answer.commit")
    let journal = storeLibrary(killed).appending(path: "assistant.sqlite3-journal")
    #expect(FileManager.default.fileExists(atPath: journal.path), "no journal was left to roll back")
    #expect(try await snapshot(killed) == before)
    #expect(try await snapshot(killed).turns.first { $0.id == "q1" }?.answer == StoreSeed.answer1)
}

// MARK: A real full disk

let askStoreVolume = ProcessInfo.processInfo.environment["PENDANT_ASSISTANT_SMALL_VOLUME"]

func emptyAskVolume(_ volume: URL) {
    try? FileManager.default.removeItem(at: volume.appending(path: "filler.bin"))
    try? FileManager.default.removeItem(at: volume.appending(path: "reserve.bin"))
}

/// Fills the volume, leaving about `slack` bytes free.
func fillAskVolume(_ volume: URL, leaving slack: Int) throws {
    let reserve = volume.appending(path: "reserve.bin")
    if slack > 0 { try Data(count: slack).write(to: reserve) }
    let filler = volume.appending(path: "filler.bin")
    guard FileManager.default.createFile(atPath: filler.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: filler)
    defer { try? handle.close() }
    var written = 0
    for size in [1 << 20, 1 << 16, 1 << 12, 512] {
        let chunk = Data(count: size)
        while written < 256 << 20, (try? handle.write(contentsOf: chunk)) != nil { written += size }
    }
    try? handle.synchronize()
    try? FileManager.default.removeItem(at: reserve)
}

/// The same operations on a real, small volume that runs out of space (CI attaches one for these). While the
/// disk is full the store shows what it held or what was written; after space is freed and Keeper relaunched,
/// the operation runs again and lands whole. Issue #61 added the star tap that removes a star; phase 4a-1 added
/// every to-do write and the version 1 upgrade; phase 4b-1 every recap write and the version 2 upgrade.
@Test(.serialized, .enabled(if: askStoreVolume != nil),
      arguments: [StoreOperation.firstQuestion, .followUp, .answer, .retryAnswer, .deleteChat, .star, .toggleStarOn, .toggleStarOff,
                  .migrateFromV1, .todoBeginDay, .todoChunk, .todoChunkAgain, .todoFinishDay, .todoPurge, .todoAdd, .todoAccept,
                  .todoEdit, .todoDue, .todoMove, .todoDeleteManual, .todoDeleteExtracted, .listCreate, .listRename, .listDelete,
                  .migrateFromV2, .recapScheduleSave, .recapScheduleUpdate, .recapScheduleDelete, .recapEntryAdd, .recapEntryUpdate,
                  .recapEntryDelete, .recapAnnounce, .recapPurge])
func aRealFullDiskLeavesAskHistoryWhole(_ operation: StoreOperation) async throws {
    let volume = URL(fileURLWithPath: try #require(askStoreVolume), isDirectory: true)
    let real = try #require(realpath(volume.path, nil))
    let resolved = URL(fileURLWithPath: String(cString: real), isDirectory: true)
    free(real)
    emptyAskVolume(resolved)
    let after = try await afterReference(operation)
    for slack in [0, 4_096, 16_384, 65_536] {
        let label: Comment = "\(operation.rawValue) with \(slack) bytes free"
        defer { emptyAskVolume(resolved) }
        let support = resolved.appending(path: "ask-\(operation.rawValue)-\(slack)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        try await operation.seed(support)
        let before = try await operation.before(support)
        try fillAskVolume(resolved, leaving: slack)
        let store = AssistantStore(support: support, now: { storeDate(0) })
        do {
            try await operation.run(store)
        } catch {
            #expect(error is AssistantStoreError, "\(label): \(error)")
        }
        if let shown = try? await snapshot(of: store) {
            #expect(shown == before || shown == after, "\(label): partial state while full: \(shown)")
        }
        await store.close()
        emptyAskVolume(resolved)
        try await expectRecovered(operation, support, before: before, after: after, label)
    }
}
#endif
