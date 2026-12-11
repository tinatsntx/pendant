import Foundation
@testable import PendantConversations
import PendantModels
@testable import PendantTranscripts
import Testing

// Phase 2a: the Phase 0 faults (issue #37) run against the conversation cache through its own adapter.
// The same `FaultPlan` as `StoreFaultTests` injects a full disk or a kill at every step that changes a
// cache file; each case then relaunches and checks that the cache is intact or rebuilt, never half-written
// in a way that shows wrong cards, and that transcripts and daily notes are untouched. Synthetic data only.

/// What the faulted charge run finds when it starts.
enum CacheOperation: String, CaseIterable, Sendable {
    /// No cache yet: the folder, the file and every day are created.
    case firstBuild
    /// A recording was re-transcribed since the last run: one day is replaced.
    case regenerate
    /// The cache holds a day that has no transcripts any more: it is removed.
    case prune
    /// The file is not a database: it is removed and rebuilt.
    case resetDamaged
    /// The file is from a newer version: it is removed and rebuilt.
    case resetNewer
    /// The file is from a newer version and a file of its own is left beside it (a stray `-shm`): both are
    /// removed, the leftover first, and the file is rebuilt.
    case resetLeftover
    /// The owner marked a recording Private after its card was written: the card is removed as the mark is
    /// saved (`removeCards(nowPrivateUnder:)`), then the charge run stores its Private card.
    case markedPrivate
    /// The same mark, but the charge run is the first to act on it (the removal at the mark failed or the app
    /// was killed first): its first step on the day removes the card's text and stores its Private card.
    case markedPrivateNoPurge

    /// The words of a recording the operation's marks make Private, which no cache file may hold once the
    /// cache has recovered.
    var privateWords: [String] { [.markedPrivate, .markedPrivateNoPurge].contains(self) ? ferryWords : [] }
}

let prunedDay = "2026-11-20"

/// The marks each operation's charge run sees: `markedPrivate` and `markedPrivateNoPurge` have day 1's second
/// recording marked.
func cacheMarks(_ operation: CacheOperation) -> TestMarks {
    operation.privateWords.isEmpty ? TestMarks() : TestMarks([cardsID(20)])
}

func cacheGenerator(_ support: URL, cache: ConversationCache? = nil, marks: TestMarks = TestMarks()) throws -> ConversationGenerator {
    let store = try TranscriptStore(directory: support.appending(path: "Transcript Library", directoryHint: .isDirectory),
                                    timeZone: .gmt)
    return ConversationGenerator(store: store, cache: cache ?? ConversationCache(support: support), marks: marks,
                                 writer: .extractiveOnly, activity: ConversationActivity(), isSyncBatchRunning: { false },
                                 now: { cardsDate(cardsDay2, "23:00:00") })
}

func seedCache(_ operation: CacheOperation, _ support: URL) async throws {
    let store = try TranscriptStore(directory: support.appending(path: "Transcript Library", directoryHint: .isDirectory),
                                    timeZone: .gmt)
    try await seedCardsLibrary(store)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    guard operation != .firstBuild else { return }
    do {
        let cache = ConversationCache(support: support)
        #expect(try await cacheGenerator(support, cache: cache).run(until: .distantFuture) == .finished)
        if operation == .prune {
            try await cache.replaceDay(StoredDay(day: prunedDay, timeZone: "GMT", fingerprint: "gone",
                                                 generatedAt: cardsDate(cardsDay1, "00:00:00"), conversations: []))
        }
    }
    let url = support.appending(path: "Assistant Cache/conversations.sqlite3")
    switch operation {
    case .regenerate:
        try await store.save(cardsTranscript(cardsID(20), start: cardsDate(cardsDay1, "09:30:00"), [
            (0, 40, "Indigo kayak rental for the river trip."), (300, 330, "The kayak rental opens at nine."),
        ]))
    case .resetDamaged:
        try Data(repeating: 0x5a, count: 8_192).write(to: url)
    case .resetNewer:
        try SQLiteDatabase(url: url).execute("PRAGMA user_version = 99")
    case .resetLeftover:
        try SQLiteDatabase(url: url).execute("PRAGMA user_version = 99")
        // A rollback-journal database never opens its `-shm`, so SQLite leaves it for the reset to remove.
        try Data(repeating: 0x5a, count: 512).write(to: support.appending(path: "Assistant Cache/conversations.sqlite3-shm"))
    case .firstBuild, .prune, .markedPrivate, .markedPrivateNoPurge:
        break
    }
}

/// What a fault-free run makes from the seeded transcripts, on a copy with no cache.
func referenceDays(_ support: URL, marks: TestMarks = TestMarks()) async throws -> [String: StoredDay] {
    let copy = support.deletingLastPathComponent().appending(path: "reference-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: copy) }
    try FileManager.default.copyItem(at: support, to: copy)
    try? FileManager.default.removeItem(at: copy.appending(path: ConversationCache.folderName))
    let cache = ConversationCache(support: copy)
    #expect(try await cacheGenerator(copy, cache: cache, marks: marks).run(until: .distantFuture) == .finished)
    var days: [String: StoredDay] = [:]
    for day in [cardsDay1, cardsDay2] {
        let stored: StoredDay = try #require(try await cache.day(day), "the reference run wrote no \(day)")
        days[day] = stored
    }
    return days
}

/// The cache's days as they stand, read with a fresh cache (a relaunch). Nil for an unreadable file.
func cachedDays(_ support: URL) async throws -> [String: StoredDay] {
    let cache = ConversationCache(support: support)
    var days: [String: StoredDay] = [:]
    for day in try await cache.days() { days[day] = try await cache.day(day) }
    return days
}

/// After a relaunch: every card shown is either exactly the reference's or not generated yet, every
/// cached whole day is as before the run or as the reference has it, and every stored card, whole day or
/// not, is exactly a card from before the run or the reference's (never half stored).
func expectNoWrongCards(_ support: URL, reference: [String: StoredDay], before: [String: StoredDay],
                        marks: TestMarks = TestMarks(), _ label: Comment) async throws {
    let store = try TranscriptStore(directory: support.appending(path: "Transcript Library", directoryHint: .isDirectory),
                                    timeZone: .gmt)
    let cache = ConversationCache(support: support)
    let reader = ConversationCardReader(store: store, cache: cache, marks: marks, activity: ConversationActivity())
    for day in [cardsDay1, cardsDay2] {
        let expected = try #require(reference[day])
        let cards = try await reader.cards(for: day)
        #expect(cards.cards.map(\.id) == expected.conversations.map(\.id), label)
        for card in cards.cards {
            switch card.state {
            case .ready(let notes, let engine):
                let row = expected.conversations.first { $0.id == card.id }
                #expect(row?.notes == notes && row?.engine == engine, "\(label): wrong card \(card.id)")
            case .notGenerated:
                break
            case .private:
                #expect(expected.conversations.first { $0.id == card.id }?.isPrivate == true, "\(label): \(card.id) shown as Private")
            case .generating:
                Issue.record("\(label): unexpected state for \(card.id)")
            }
        }
    }
    for (day, stored) in try await cachedDays(support) {
        #expect(stored == reference[day] || stored == before[day], "\(label): half-written day \(day)")
    }
    for day in [cardsDay1, cardsDay2] {
        for row in try await cache.conversations(on: day) {
            let known = (reference[day]?.conversations ?? []) + (before[day]?.conversations ?? [])
            #expect(known.contains(row), "\(label): half-stored card \(row.id)")
        }
    }
}

/// Relaunch on `support` and check it fully: no wrong cards, transcripts untouched, then a fault-free
/// charge run rebuilds exactly the reference and leaves only the cache's own files, which hold none of
/// `privateWords` (the text of a recording the marks make Private) in any byte.
func expectCacheRecovered(_ support: URL, reference: [String: StoredDay], before: [String: StoredDay],
                          transcripts: [String: String], marks: TestMarks = TestMarks(), privateWords: [String] = [],
                          _ label: Comment) async throws {
    try await expectNoWrongCards(support, reference: reference, before: before, marks: marks, label)
    let library = support.appending(path: "Transcript Library", directoryHint: .isDirectory)
    #expect(fileDigests(library) == transcripts, "\(label): transcripts or daily notes changed")
    let cache = ConversationCache(support: support)
    #expect(try await cacheGenerator(support, cache: cache, marks: marks).run(until: .distantFuture) == .finished, label)
    #expect(try await cache.days() == [cardsDay1, cardsDay2], label)
    for day in [cardsDay1, cardsDay2] {
        #expect(try await cache.day(day) == reference[day], "\(label): \(day) not rebuilt")
    }
    #expect(fileDigests(library) == transcripts, "\(label): transcripts or daily notes changed by the rebuild")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: support.appending(path: ConversationCache.folderName).path)) ?? []
    for file in files {
        #expect(["conversations.sqlite3", "conversations.sqlite3-journal"].contains(file), "\(label): unexpected file \(file)")
    }
    let siblings = try FileManager.default.contentsOfDirectory(atPath: support.path).sorted()
    #expect(siblings == ["Assistant Cache", "Transcript Library"], label)
    let held = cacheFilesHold(support, privateWords)
    #expect(held.isEmpty, "\(label): text from the Private recording left in the cache files: \(held)")
}

/// One case: seed, run with the fault at checkpoint `target` (none: record the steps), check the cache
/// while the disk is still full, then relaunch and check it fully.
func runCacheFaultCase(_ operation: CacheOperation, target: Int?, fault: InjectedFault) async throws -> FaultOutcome {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    try await seedCache(operation, support)
    let marks = cacheMarks(operation)
    let reference = try await referenceDays(support, marks: marks)
    let before = try await cachedDays(support)
    let transcripts = fileDigests(support.appending(path: "Transcript Library", directoryHint: .isDirectory))

    let plan = FaultPlan(target: target, fault: fault, library: support, killedCopy: killed)
    let cache = ConversationCache(support: support)
    await cache.setCheckpoint { try plan.check($0) }
    // A kill at a commit then leaves a genuinely hot journal in the copy.
    await cache.setSpillsBeforeCommit(true)
    var succeeded = true
    do {
        // A mark saved in the app removes the cards it makes Private at once; the charge run comes later.
        if operation == .markedPrivate { try await cache.removeCards(nowPrivateUnder: marks) }
        _ = try await cacheGenerator(support, cache: cache, marks: marks).run(until: .distantFuture)
    } catch { succeeded = false }
    let label: Comment = "\(operation.rawValue), \(fault.rawValue) at checkpoint \(target.map { String($0) } ?? "none") (\(plan.firedStep ?? "-"))"
    guard let target else {
        try await expectCacheRecovered(support, reference: reference, before: before, transcripts: transcripts, marks: marks,
                                       privateWords: operation.privateWords, label)
        return FaultOutcome(steps: plan.steps, succeeded: succeeded)
    }
    #expect(plan.firedStep != nil, "\(label): checkpoint \(target) never ran")
    #expect(!succeeded, "\(label): the run succeeded through a fault")
    switch fault {
    case .fullDisk:
        // While the disk is still full, cards are right or missing, and the transcripts are untouched.
        try await expectNoWrongCards(support, reference: reference, before: before, marks: marks, label)
        plan.free()
        try await expectCacheRecovered(support, reference: reference, before: before, transcripts: transcripts, marks: marks,
                                       privateWords: operation.privateWords, label)
    case .kill:
        try await expectCacheRecovered(killed, reference: reference, before: before, transcripts: transcripts, marks: marks,
                                       privateWords: operation.privateWords, label)
    }
    return FaultOutcome(steps: plan.steps, succeeded: succeeded)
}

@Test(arguments: CacheOperation.allCases)
func everyCacheWriteStepSurvivesAFullDiskAndAKill(_ operation: CacheOperation) async throws {
    let dry = try await runCacheFaultCase(operation, target: nil, fault: .fullDisk)
    #expect(dry.succeeded, "\(operation.rawValue) failed without a fault")
    #expect(!dry.steps.isEmpty)
    for target in dry.steps.indices {
        for fault in [InjectedFault.fullDisk, .kill] {
            _ = try await runCacheFaultCase(operation, target: target, fault: fault)
        }
    }
}

/// The checkpoints cover every write the cache makes.
@Test func theCacheHarnessSeesEveryWriteStep() async throws {
    var steps: [CacheOperation: [String]] = [:]
    for operation in CacheOperation.allCases {
        steps[operation] = try await runCacheFaultCase(operation, target: nil, fault: .fullDisk).steps
    }
    // Each card is stored as it is written, then its day is stored whole: day 2 has one card, day 1 three.
    let cards = ["cache.conversation.commit", "cache.day.commit",
                 "cache.conversation.commit", "cache.conversation.commit", "cache.conversation.commit", "cache.day.commit"]
    #expect(steps[.firstBuild] == ["cache.directory.create", "cache.directory.exclude", "cache.create", "cache.schema.commit"] + cards)
    #expect(steps[.regenerate] == ["cache.conversation.commit", "cache.day.commit"])
    #expect(steps[.prune] == ["cache.prune.commit"])
    let reset = ["cache.reset.remove", "cache.create", "cache.schema.commit"] + cards
    #expect(steps[.resetDamaged] == reset)
    #expect(steps[.resetNewer] == reset)
    // A file left beside the database is removed before the database itself.
    #expect(steps[.resetLeftover] == ["cache.reset.journal.remove"] + reset)
    // The mark removes the card's row at once; the charge run then stores its Private card before any other
    // work on the day, and stores the day whole.
    #expect(steps[.markedPrivate] == ["cache.purge.commit", "cache.private.commit", "cache.day.commit"])
    // Without the removal at the mark, the charge run's first step on the day removes the text.
    #expect(steps[.markedPrivateNoPurge] == ["cache.private.commit", "cache.day.commit"])
}

/// A kill in the middle of a card's transaction, with its pages already in the file, rolls back on the next
/// open: the day keeps its old cards, still whole.
@Test func aHotJournalFromAKilledCacheWriteIsRolledBack() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    try await seedCache(.regenerate, support)
    let before = try await cachedDays(support)
    let killed = root.appending(path: "killed", directoryHint: .isDirectory)
    let plan = FaultPlan(target: 0, fault: .kill, library: support, killedCopy: killed)
    let cache = ConversationCache(support: support)
    await cache.setCheckpoint { try plan.check($0) }
    await cache.setSpillsBeforeCommit(true)
    await #expect(throws: SimulatedKill.self) { try await cacheGenerator(support, cache: cache).run(until: .distantFuture) }
    #expect(plan.firedStep == "cache.conversation.commit")
    let journal = killed.appending(path: "Assistant Cache/conversations.sqlite3-journal")
    #expect(FileManager.default.fileExists(atPath: journal.path), "no journal was left to roll back")
    #expect(try await cachedDays(killed) == before)
}

// MARK: A real full disk

let conversationsVolume = ProcessInfo.processInfo.environment["PENDANT_CONVERSATIONS_SMALL_VOLUME"]

/// The same runs on a real, small volume that runs out of space (CI attaches its own volume for these, so
/// they never share space with `FullVolumeParityTests`). While the disk is full, cards are right or missing;
/// after space is freed and Keeper relaunched, the next run rebuilds exactly the reference.
@Test(.serialized, .enabled(if: conversationsVolume != nil), arguments: [CacheOperation.firstBuild, .regenerate])
func aRealFullDiskLeavesTheCacheIntactOrRebuilt(_ operation: CacheOperation) async throws {
    let volume = URL(fileURLWithPath: try #require(conversationsVolume), isDirectory: true)
    emptyVolume(volume)
    for slack in [0, 4_096, 16_384, 65_536] {
        let label: Comment = "\(operation.rawValue) with \(slack) bytes free"
        defer { emptyVolume(volume) }
        let support = volume.appending(path: "cards-\(operation.rawValue)-\(slack)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        try await seedCache(operation, support)
        let reference = try await referenceDays(support)
        let before = try await cachedDays(support)
        let transcripts = fileDigests(support.appending(path: "Transcript Library", directoryHint: .isDirectory))
        let filler = try fillVolume(volume, leaving: slack)
        var succeeded = true
        do { _ = try await cacheGenerator(support).run(until: .distantFuture) } catch { succeeded = false }
        if slack == 0 { #expect(!succeeded, "\(label): the run succeeded on a full volume") }
        try await expectNoWrongCards(support, reference: reference, before: before, label)
        try FileManager.default.removeItem(at: filler)
        try await expectCacheRecovered(support, reference: reference, before: before, transcripts: transcripts, label)
    }
}
