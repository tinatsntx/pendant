import Foundation
@testable import PendantConversations
import PendantModels
import PendantModelsTesting
import PendantTodayListing
@testable import PendantTranscripts
@testable import PendantTranscriptsUI
import Testing

// Phase 2b: Today's conversation cards, end to end from the transcripts and the cache through the cards' read
// API (`TodayCardsLoader`) to what the day page shows (`TodayCardFeed`). Synthetic data only.

/// What Today's page holds for `day`, read as Today reads it.
func todayPage(_ world: CardsWorld, _ day: String, marks: any PrivacyMarks = TestMarks(),
               privacy: TodayCardFeed.Privacy = .current) async -> TodayCardFeed.Page {
    TodayCardFeed.page(await TodayCardsLoader.source(world.reader(marks: marks), day: day), privacy: privacy)
}

/// Every word of every row's text and topics, for checking that no text leaks.
func shownText(_ page: TodayCardFeed.Page) -> String {
    page.rows.flatMap { [$0.title, $0.summary].compactMap { $0 } + $0.topics.map(\.title) }.joined(separator: " ")
}

/// Three internal gaps in a day are four cards on Today, each with its notes.
@Test func todayShowsFourCardsForThreeGaps() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await world.store.save(cardsTranscript(cardsID(60), start: cardsDate(cardsDay1, "08:00:00"), [
        (0, 30, "Morning standup about the gallery move."), (60, 90, "The gallery crates arrive Thursday."),
        (1_000, 1_030, "Lunch order for the whole team."),
        (2_000, 2_030, "Afternoon call about the printer lease."), (2_100, 2_130, "The printer lease ends in March."),
        (3_500, 3_530, "Evening note about the dentist appointment."),
    ]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let page = await todayPage(world, cardsDay1)
    #expect(page.rows.count == 4)
    #expect(page.rows.allSatisfy { $0.title != nil && $0.status == TodayCardFeed.extractiveStatus })
    #expect(page.rows.map(\.playsFrom?.offset) == [0, 1_000, 2_000, 3_500])
    #expect(page.passages == .folded)
}

/// A topic row plays from the passage where its topic first comes up, as the model gave it.
@Test func todayTopicRowsPlayFromTheirFirstPassage() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let writer = ConversationWriter(provider: replyProvider())
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished)
    let row = try #require(await todayPage(world, cardsDay1).rows.first)
    #expect(row.title == "Synthetic planning talk")
    #expect(row.status == TodayCardFeed.modelStatus)
    #expect(row.topics == [TodayCardTopic(title: "Lantern budget", passage: TodayPassageLink(recordingID: cardsID(10), offset: 60))])
    #expect(row.playsFrom == TodayPassageLink(recordingID: cardsID(10), offset: 0))
}

/// After a re-transcription Today shows the new conversations, never the old notes: until the next charge
/// run the changed card has no notes (and the passages stay listed), then it has the new ones.
@Test func todayShowsRegeneratedCardsAndNeverStaleOnes() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(shownText(await todayPage(world, cardsDay1)).contains("Ferry"))

    try await world.store.save(cardsTranscript(cardsID(20), start: cardsDate(cardsDay1, "09:30:00"), [
        (0, 40, "Indigo kayak rental for the river trip."), (300, 330, "The kayak rental opens at nine."),
    ]))
    let waiting = await todayPage(world, cardsDay1)
    #expect(waiting.rows.count == 3)
    for word in ferryWords { #expect(!shownText(waiting).contains(word), "stale text: \(word)") }
    #expect(waiting.rows[1].title == nil && waiting.rows[1].status == TodayCardFeed.notWrittenStatus)
    #expect(waiting.passages == .listed)
    #expect(waiting.notice == TodayCardFeed.notReadyNotice)

    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let rewritten = await todayPage(world, cardsDay1)
    #expect(shownText(rewritten).contains("kayak") || shownText(rewritten).contains("Kayak"))
    for word in ferryWords { #expect(!shownText(rewritten).contains(word), "stale text: \(word)") }
    #expect(rewritten.passages == .folded)
}

/// A Private recording's card shows its time and duration only, at once, before any charge run rewrites the
/// cache; so does a card whose mark is only held so far (asked for, not yet written).
@Test func todayReducesAPrivateCardToTimeAndDuration() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)

    let page = await todayPage(world, cardsDay1, marks: TestMarks([cardsID(20)]))
    #expect(page.rows.map(\.isPrivate) == [false, true, false])
    let row = page.rows[1]
    #expect(row.title == nil && row.summary == nil && row.topics.isEmpty && row.playsFrom == nil)
    #expect(row.duration == TodayCardFeed.durationText(330))
    for word in ferryWords { #expect(!shownText(page).contains(word), "Private text shown: \(word)") }

    // A held mark, not yet written: the day 2 card is Private already.
    let (_, stored) = storedMarks(world)
    #expect(await todayPage(world, cardsDay2, marks: stored).rows.map(\.isPrivate) == [false])
    let range = try #require(RecordingRange(recordingID: cardsID(40)))
    stored.pending.hold(PrivateMarkSet(recordingRanges: [range]), key: "test")
    let held = await todayPage(world, cardsDay2, marks: stored)
    #expect(held.rows.map(\.isPrivate) == [true])
    for word in bicycleWords { #expect(!shownText(held).contains(word), "Private text shown: \(word)") }
}

/// Marks that cannot be judged (a day marked while the archive index has never published a scan, as on a
/// locked iPhone) fail closed: every card shows its time and duration only.
@Test func todayFailsClosedWhenPrivacyCannotBeJudged() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let (library, marks) = storedMarks(world)
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    #expect(await marks.unavailable() != nil)
    for day in [cardsDay1, cardsDay2] {
        let page = await todayPage(world, day, marks: marks)
        #expect(!page.rows.isEmpty)
        #expect(page.rows.allSatisfy { $0.isPrivate && $0.title == nil }, "\(day)")
        #expect(shownText(page).isEmpty)
    }
}

/// Review of PR #56: while the marks cannot judge (here: a day marked and the privacy index never published),
/// the loader says so, so Today shows "can't be read" with time and duration only, and reads again, instead
/// of labelling every card Private. Once the marks can judge, the same loader reads them as judged.
@Test func todaysLoaderReportsMarksThatCannotJudge() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let (library, marks) = storedMarks(world)
    let reader = world.reader(marks: marks)
    let loader = TodayCardsLoader(reader: { reader }, privacyKnown: { await marks.unavailable() == nil })
    let judged = await loader.load(cardsDay1)
    #expect(judged.privacyKnown)
    #expect(TodayCardFeed.page(judged.source, privacy: .current).rows.allSatisfy { $0.title != nil })

    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    let unjudged = await loader.load(cardsDay1)
    #expect(!unjudged.privacyKnown)
    let page = TodayCardFeed.page(unjudged.source, privacy: .unknown)
    #expect(page.rows.count == 3)
    #expect(page.rows.allSatisfy { !$0.isPrivate && $0.title == nil && $0.status == TodayCardFeed.unknownStatus })
    #expect(shownText(page).isEmpty)
}

/// A cache that exists but cannot be opened now (here: no permission, as a locked iPhone denies it) gives no
/// cards at all: Today keeps its content from before cards. No card text is shown.
@Test func todayFallsBackWhenTheCacheCannotBeOpened() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let url = world.cache.url
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
    // A fresh cache, as Keeper opens for each read.
    let reader = ConversationCardReader(store: world.store, cache: ConversationCache(support: world.support), marks: TestMarks())
    let source = await TodayCardsLoader.source(reader, day: cardsDay1)
    #expect(source == .unavailable)
    let page = TodayCardFeed.page(source, privacy: .current)
    #expect(page.rows.isEmpty && page.passages == .listed && page.notice == TodayCardFeed.unavailableNotice)
}

/// Before any charge run, a day with transcripts shows its conversations without notes, and its passages.
@Test func todayShowsCardsNotReadyYetWithThePassages() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let page = await todayPage(world, cardsDay1)
    #expect(page.rows.count == 3)
    #expect(page.rows.allSatisfy { $0.title == nil && $0.status == TodayCardFeed.notWrittenStatus && $0.playsFrom != nil })
    #expect(page.passages == .listed)
    #expect(!FileManager.default.fileExists(atPath: world.cache.url.path), "reading created the cache")
}

/// A daily note written before cards stays searchable, and its passages still open playback at their
/// anchors, once the day has cards; Today folds the passages behind a row but never removes them.
@Test func aPreUpgradeDailyNoteStaysSearchableWithPassagePlayback() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: world.store)
    let before = try await world.store.transcriptDay(cardsDay1)
    #expect(before.summary != nil)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)

    #expect(try await world.store.searchSummaries("lantern").map(\.day).contains(cardsDay1))
    let after = try await world.store.transcriptDay(cardsDay1)
    #expect(after.summary?.text == before.summary?.text)
    #expect(after.passages.map(\.recordingID) == before.passages.map(\.recordingID))
    #expect(after.passages.map(\.offset) == before.passages.map(\.offset))
    #expect(after.passages.contains { $0.recordingID == cardsID(10) && $0.offset == 60 })
    #expect(await todayPage(world, cardsDay1).passages == .folded)
}

// MARK: Review round 1 of PR #56

/// B3: a marks file that cannot be read makes every card read as Private, but that is not a decision: the read
/// reports the marks could not judge (the rule the charge run uses, `ConversationPrivacy.isUnknown`), whether or
/// not the host adds a check of its own, so Today says "can't be read" and reads again.
@Test func todaysLoaderReportsAnUnreadableMarksFile() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let (library, marks) = storedMarks(world)
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    try Data("not the marks file".utf8).write(to: library.directory.appending(path: "private-marks.json"))
    #expect(throws: (any Error).self) { try library.loadPrivateMarks() }

    let reader = world.reader(marks: marks)
    for loader in [TodayCardsLoader(reader: { reader }),
                   TodayCardsLoader(reader: { reader }, privacyKnown: { await marks.unavailable() == nil })] {
        let read = await loader.load(cardsDay1)
        #expect(!read.privacyKnown)
        let page = TodayCardFeed.page(read.source, privacy: .unknown)
        #expect(page.rows.count == 3)
        #expect(page.rows.allSatisfy { !$0.isPrivate && $0.status == TodayCardFeed.unknownStatus })
        #expect(shownText(page).isEmpty)
    }
}

/// B4: a read that fails after the cache opened (here: another connection holds the file's lock past the
/// timeout) is a cache Today cannot read now, not cards without notes: Today falls back to its content from
/// before cards.
@Test func todayFallsBackWhenACacheReadFailsAfterItOpened() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.cache.day(cardsDay1) != nil)  // the cache's connection is open
    let holder = try SQLiteDatabase(url: world.cache.url, create: false)
    try holder.execute("BEGIN EXCLUSIVE")
    defer { try? holder.execute("ROLLBACK") }
    let source = await TodayCardsLoader.source(world.reader(), day: cardsDay1)
    #expect(source == .unavailable)
}

/// B9c: a cache file that is not a database at all is one the next charge run rebuilds: Today shows the
/// conversations without notes, and the passages, and no text.
@Test func todayShowsCardsWithoutNotesOverADamagedCache() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    try Data(repeating: 0x5A, count: 8_192).write(to: world.cache.url)
    let reader = ConversationCardReader(store: world.store, cache: ConversationCache(support: world.support), marks: TestMarks())
    let page = TodayCardFeed.page(await TodayCardsLoader.source(reader, day: cardsDay1), privacy: .current)
    #expect(page.rows.count == 3)
    #expect(page.rows.allSatisfy { $0.title == nil && $0.status == TodayCardFeed.notWrittenStatus })
    #expect(shownText(page).isEmpty)
    #expect(page.passages == .listed && page.notice == TodayCardFeed.notReadyNotice)
}

/// Codex review of d0c153c: Today, with every card already holding notes, sees a charge run that replaces the
/// extractive notes with the model's: the loader's runs show a run ended since the read, and the next read shows
/// the model's notes and attribution.
@Test func todaysLoaderSeesAChargeRunRewriteCompleteCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let activity = ConversationActivity()
    #expect(try await world.generator(activity: activity).run(until: .distantFuture) == .finished)
    let reader = world.reader(activity: activity)
    let loader = TodayCardsLoader(reader: { reader }, activity: activity)
    let first = await loader.load(cardsDay1)
    let before = TodayCardFeed.page(first.source, privacy: .current)
    #expect(before.rows.allSatisfy { $0.status == TodayCardFeed.extractiveStatus } && before.notice == nil)
    #expect(!TodayCardFeed.cardsMayHaveChanged(since: first.writes, now: loader.writes()))

    let writer = ConversationWriter(provider: replyProvider())
    #expect(try await world.generator(writer: writer, activity: activity).run(until: .distantFuture) == .finished)
    #expect(TodayCardFeed.cardsMayHaveChanged(since: first.writes, now: loader.writes()))
    #expect(TodayCardFeed.readsAgain(before, privacy: .current, hasRead: true,
                                     cardsWritten: TodayCardFeed.cardsMayHaveChanged(since: first.writes, now: loader.writes())))
    let second = await loader.load(cardsDay1)
    let after = TodayCardFeed.page(second.source, privacy: .current)
    #expect(after.rows.first?.title == "Synthetic planning talk")
    #expect(after.rows.allSatisfy { $0.status == TodayCardFeed.modelStatus })
    #expect(!TodayCardFeed.cardsMayHaveChanged(since: second.writes, now: loader.writes()))
}
