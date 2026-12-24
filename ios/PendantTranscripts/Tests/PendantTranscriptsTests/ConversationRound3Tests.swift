import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import PendantConversations
@testable import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 2a, review round 3 (PR #49): a card commit racing with a Private mark saved in the app, the removal
// at the mark when the marks cannot judge, model errors a retry cannot fix, a recording's end when its clock
// drift was corrected, and cards whose sources name no recording. Synthetic data only.

/// Day 2's conversation (recording 40) as the extractive writer words it.
let bicycleWords = ["Violet", "violet", "Bicycle", "bicycle", "workshop", "brakes"]

/// The words among `words` that the cache's database or its journal hold, as raw bytes, free pages included.
func cacheFilesHold(_ support: URL, _ words: [String]) -> [String] {
    let folder = support.appending(path: ConversationCache.folderName, directoryHint: .isDirectory)
    var found: [String] = []
    for name in [ConversationCache.fileName, ConversationCache.fileName + "-journal"] {
        guard let raw = try? Data(contentsOf: folder.appending(path: name)) else { continue }
        found += words.filter { raw.range(of: Data($0.utf8)) != nil }.map { "\(name): \($0)" }
    }
    return found
}

/// True the first time only, from any thread.
final class FirstTime: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func claim() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}

/// Counts requests from any thread.
final class RequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// The owner marks day 2's recording Private in the app, and Keeper removes the cards it makes Private at
/// once, from its own `ConversationCache` and connection (`KeeperAutomation.removeConversationCardsNowPrivate`).
func markRecording40AndRemoveItsCards(_ world: CardsWorld, library: AssistantLibrary, marks: StoredPrivacyMarks) async {
    do {
        try library.setPrivate(true, recording: cardsID(40))
        try await ConversationCache(support: world.support).removeCards(nowPrivateUnder: marks)
    } catch {
        Issue.record("the mark or the removal failed: \(error)")
    }
}

// MARK: R3-1. A card commit racing with a mark saved in the app

/// Round 3, R3-1, window A: the mark is saved, and its cards removed, after the generator's last check of a
/// card and before that card's commit. The commit must not leave the now-Private text on disk. Before, it
/// stored the text after the removal had run, and nothing removed it until a later charge run.
@Test func aMarkSavedBetweenACardsLastCheckAndItsCommitLeavesNoText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let (library, marks) = storedMarks(world)
    let once = FirstTime()
    // Day 2 is written first; its one card is the run's first card commit.
    await world.cache.setBeforeWrite { step in
        guard step == "cache.conversation.commit", once.claim() else { return }
        await markRecording40AndRemoveItsCards(world, library: library, marks: marks)
    }
    let outcome = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(outcome == .privacyChanged)
    #expect(try cachedRows(world, cardsDay2).allSatisfy { !$0.hasText }, "a card with text from the Private recording")
    #expect(cacheFilesHold(world.support, bicycleWords).isEmpty, "text from the Private recording left in the cache files")
}

/// Round 3, R3-1, window B: the mark is saved, and its cards removed, after the generator's last check of a
/// day and before the day is stored whole. Storing the day must not put the removed text back. Before,
/// `replaceDay` inserted the card read before the mark again and the run ended as if nothing had changed.
@Test func aMarkSavedBetweenADaysLastCheckAndItsCommitLeavesNoText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let (library, marks) = storedMarks(world)
    let once = FirstTime()
    // Day 2's card is stored first, then the day whole: the run's first day commit.
    await world.cache.setBeforeWrite { step in
        guard step == "cache.day.commit", once.claim() else { return }
        await markRecording40AndRemoveItsCards(world, library: library, marks: marks)
    }
    let outcome = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(outcome == .privacyChanged)
    #expect(try cachedRows(world, cardsDay2).allSatisfy { !$0.hasText }, "a card with text from the Private recording")
    #expect(cacheFilesHold(world.support, bicycleWords).isEmpty, "text from the Private recording left in the cache files")
}

// MARK: R3-5 and R3-6b. The removal fails closed

/// Round 3, R3-5: a card whose sources read back as an empty list names no recording, so no mark can vouch
/// for it, as for sources that do not read back at all. Both go. Before, the empty list was kept.
@Test func aCardWhoseSourcesNameNoRecordingIsRemoved() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let rows = try cachedRows(world, cardsDay1)
    let ferry = try #require(rows.first { $0.recordings == [cardsID(20)] }).id
    let garden = try #require(rows.first { $0.recordings == [cardsID(30)] }).id
    let db = try SQLiteDatabase(url: world.cache.url, create: false)
    try db.execute("UPDATE conversations SET sources = ? WHERE id = ?", ["[]", ferry])
    try db.execute("UPDATE conversations SET sources = ? WHERE id = ?", ["not a list of sources", garden])

    try await ConversationCache(support: world.support).removeCards(nowPrivateUnder: TestMarks())
    let left = try cachedRows(world, cardsDay1).map(\.id)
    #expect(!left.contains(ferry), "a card with an empty source list was kept")
    #expect(!left.contains(garden), "a card with sources that do not read back was kept")
    #expect(left.count == 1)
    #expect(cacheFilesHold(world.support, ferryWords).isEmpty, "the removed card's text left in the cache files")
    #expect(try await world.cache.days() == [cardsDay2])
}

/// Round 3, R3-6b: marks that judge every recording Private remove every card with text and every whole
/// day's mark, and the text is gone from the file.
@Test func marksThatJudgeEveryRecordingPrivateRemoveEveryCardWithText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(!cacheFilesHold(world.support, ferryWords + bicycleWords).isEmpty, "the cards' text was never stored")

    try await ConversationCache(support: world.support).removeCards(nowPrivateUnder: EveryRecordingPrivate())
    #expect(try cachedRows(world, cardsDay1).isEmpty)
    #expect(try cachedRows(world, cardsDay2).isEmpty)
    #expect(try await world.cache.days().isEmpty)
    #expect(cacheFilesHold(world.support, ferryWords + bicycleWords).isEmpty, "text left in the cache files")
}

/// Round 3, R3-2 and R3-6b: marks that cannot judge now (a day marked while the archive index has never
/// published a scan, as on a locked iPhone) count every recording as Private, so the removal at the mark
/// removes every card with text. Keeper refreshes the index first (`ConversationCardsSourceGuardTests`), so
/// this happens only when the refresh cannot help.
@Test func marksThatCannotJudgeRemoveEveryCardWithText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let (library, marks) = storedMarks(world)
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    #expect(await marks.unavailable() != nil)

    try await ConversationCache(support: world.support).removeCards(nowPrivateUnder: marks)
    #expect(try cachedRows(world, cardsDay1).isEmpty)
    #expect(try cachedRows(world, cardsDay2).isEmpty)
    #expect(try await world.cache.days().isEmpty)
    #expect(cacheFilesHold(world.support, ferryWords + bicycleWords).isEmpty, "text left in the cache files")
}

// MARK: R3-3. Model errors a retry cannot fix

/// What Apple's on-device provider throws when its model does not support the transcript's language, or nil
/// where Apple's model does not exist.
func appleUnsupportedLanguageError() -> ModelError? {
    #if canImport(FoundationModels)
    if #available(iOS 26, macOS 26, *) {
        let error = LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(.init(debugDescription: "synthetic"))
        return AppleOnDeviceProvider.mapped(error) as? ModelError
    }
    #endif
    return nil
}

/// Errors that the same request would meet again on the next run.
let finalModelErrors: [ModelError] = [.contextTooLong, .invalidResponse, .blocked(.featureNotAllowed)]
    + (appleUnsupportedLanguageError().map { [$0] } ?? [])

/// Round 3, R3-3: Apple's model is available on this Mac, so the unsupported-language error is one of the
/// cases the test below runs.
@Test func theUnsupportedLanguageErrorIsAmongTheCasesTested() {
    #if canImport(FoundationModels)
    if #available(iOS 26, macOS 26, *) {
        #expect(appleUnsupportedLanguageError() != nil)
        #expect(finalModelErrors.count == 4)
        return
    }
    #endif
    Issue.record("Apple's model needs macOS 26: the unsupported-language case is not run here")
}

/// Round 3, R3-3: an error that the same request would meet again (a language the model does not support, a
/// transcript too long for it, an answer it cannot give in the form asked, a request refused before it was
/// sent) is final. The card keeps its extractive notes under the model's writer, the run finishes, and the
/// next run does not ask the model again. Before, the unsupported language was taken for a busy model: the
/// card was asked for on every run and the charging step asked for runs for it.
@Test(arguments: finalModelErrors)
func aModelErrorARetryCannotFixIsFinal(_ error: ModelError) async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let requests = RequestCount()
    let provider = SendHookProvider(base: ScriptedModelProvider(script: [.fail(error)])) { _ in requests.add() }
    let writer = ConversationWriter(provider: provider)
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished, "\(error)")
    let asked = requests.value
    #expect(asked >= 4, "\(error): the model was not asked for every card")
    let cards = try await world.reader().cards(for: cardsDay1).cards
    #expect(cards.count == 3 && cards.allSatisfy { card in
        if case .ready(_, .extractive) = card.state { return true }
        return false
    }, "\(error)")
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished, "\(error)")
    #expect(requests.value == asked, "\(error): the model was asked again")
    #expect(try await world.generator(writer: writer).needsWork() == false, "\(error)")
}

// MARK: R3-4. A recording's end after a clock correction

/// Round 3, R3-4: a recording's end on the wall clock comes from the gaps its last words know of, not the
/// largest drift any words show. Here the clock ran 20 minutes ahead for the first ten minutes of audio and
/// was then corrected, so the recording ends at 10:50, and the next one, at 10:53, is a new conversation.
/// Before, the early drift moved the end to 11:10 and the two were joined.
@Test func aRecordingEndUsesTheDriftOfItsLastWords() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let first = cardsDate(cardsDay1, "10:00:00")
    let corrected: @Sendable (TimeInterval) -> Date = { first.addingTimeInterval($0 + ($0 < 600 ? 1_200 : 0)) }
    // Talk every 290 s of audio; the last words end at 10:48:50 on the wall clock.
    let segments: [(TimeInterval, TimeInterval, String)] = (0..<11).map {
        (TimeInterval($0) * 290, TimeInterval($0) * 290 + 30, "Pewter clock repair, part \($0).")
    }
    try await world.store.save(cardsTranscript(cardsID(60), start: first, segments),
                               sourceRevision: RecordingRevision(start: first, duration: 3_000, revision: "r60"),
                               wallClockAt: corrected)
    let second = cardsDate(cardsDay1, "10:53:00")
    try await world.store.save(cardsTranscript(cardsID(61), start: second, [(10, 40, "Linen curtains for the studio."),
                                                                            (200, 230, "The linen curtains arrive on Friday.")]),
                               sourceRevision: RecordingRevision(start: second, duration: 600, revision: "r61"), wallClockAt: nil)
    let cards = try await world.reader().cards(for: cardsDay1).cards
    #expect(cards.map { $0.sources.map(\.recordingID) } == [[cardsID(60)], [cardsID(61)]])
}

// MARK: Pause

/// A pause over part of a recording, with no day or recording marked, removes that recording's card with the call Keeper
/// makes at the tap, and keeps it out of the next run. The other day's cards stay.
@Test func aPauseRemovesItsCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let starts: [UInt32: Date] = [30: cardsDate(cardsDay1, "11:00:00"), 40: cardsDate(cardsDay2, "15:00:00")]
    // Saved with the pages they were made from. A pause, like a day mark, makes a transcript without them Private.
    for (page, words) in [(UInt32(30), ["Saffron garden watering plan for the dry week.", "The garden hose by the shed is cracked."]),
                          (40, ["Violet bicycle repair at the corner workshop.", "The bicycle chain and both brakes get replaced."])] {
        let start = try #require(starts[page])
        try await world.store.save(cardsTranscript(cardsID(Int(page)), start: start, [(0, 25, words[0]), (50, 75, words[1])]),
                                   sourceRevision: RecordingRevision(start: start, duration: 600, revision: "\(page):\(page):1"), wallClockAt: nil)
    }
    let archive = ArchivePageIndex()
    archive.publish(ArchivePageClock(pages: starts.map { page, start in
        ArchivePageClock.Page(device: "synthdev", session: 1, epoch: "epoch1", page: page, span: DateInterval(start: start, duration: 600))
    }), from: archive.beginScan())
    let sources = Dictionary(uniqueKeysWithValues: try starts.keys.map { page in
        let id = cardsID(Int(page))
        return (id, TranscriptSource(range: try #require(RecordingRange(recordingID: id)), endKnown: true, span: nil))
    })
    let library = AssistantLibrary(support: world.support)
    let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(sources), archive: archive)
    _ = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(!cacheFilesHold(world.support, bicycleWords).isEmpty, "the card's text was never stored")

    try library.endPause(as: PrivateStretch(start: cardsDate(cardsDay2, "15:04:00"), end: cardsDate(cardsDay2, "15:06:00")))
    #expect(await marks.privateRecordings(among: Set(sources.keys)) == [cardsID(40)])
    try await ConversationCache(support: world.support).removeCards(nowPrivateUnder: marks)
    #expect(cacheFilesHold(world.support, bicycleWords).isEmpty, "text from the pause left in the cache files")
    _ = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(try cachedRows(world, cardsDay2).allSatisfy { !$0.hasText }, "a card written from the pause")
    #expect(cacheFilesHold(world.support, bicycleWords).isEmpty, "text from the pause back in the cache files")
    #expect(try cachedRows(world, cardsDay1).contains { $0.hasText })
}
