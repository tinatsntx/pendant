import Foundation
@testable import PendantConversations
import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 2a, review round 2 (PR #49): text from a recording marked Private after its card was written, a
// recording split with gaps between its pages, a model that is busy for a moment, a charging run that expires
// right after transcription, a day that has never been readable, and tests for guards nothing exercised.
// Synthetic data only.

/// Day 1's second conversation (recording 20) as the extractive writer words it.
let ferryWords = ["Cobalt", "cobalt", "Ferry", "ferry", "timetable", "island"]

func cacheFileHolds(_ world: CardsWorld, _ words: [String]) throws -> [String] {
    let raw = try Data(contentsOf: world.cache.url)
    return words.filter { raw.range(of: Data($0.utf8)) != nil }
}

// MARK: M1. Text from a recording marked Private later

/// Round 2, M1: a recording marked Private after its card was written loses that card's text on the next
/// charge run before anything else is done with its day, even when the run stops part way through the day
/// (here a sync batch starting while the day's first card is written). Before, the Private card was only
/// stored when the whole day finished, so the old title, summary and topics stayed on disk.
@Test func anInterruptedDayLeavesNoOldTextForANowPrivateCard() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(try !cacheFileHolds(world, ferryWords).isEmpty, "the card's text was never stored")

    marks.mark(cardsID(20))
    // The model is available now, so every card is written again. Day 2 is written first (one request);
    // a sync batch starts while day 1's first card is with the model, so day 1 stops before storing it.
    let probe = ScriptProbe()
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)), marks: marks,
                                            sync: { probe.requests.count >= 2 }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    #expect(probe.requests.count == 2)
    for row in try cachedRows(world, cardsDay1) where row.recordings.contains(cardsID(20)) {
        #expect(row.isPrivate && !row.hasText, "\(row.id) keeps text from a Private recording")
    }
    #expect(try cacheFileHolds(world, ferryWords).isEmpty, "text from the Private recording left in the file")
    #expect(try await world.reader(marks: marks).cards(for: cardsDay1).cards[1].state == .private)
}

/// Round 2, M1: a re-transcription that splits a day differently leaves cards whose conversations no longer
/// exist. They go with the day's first step of the next run, not only when the whole day finishes.
@Test func aReSplitDayDropsCardsThatNoLongerExist() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    // Recording 20 is transcribed again and its first words now come 100 s in: its conversation's ID changes.
    try await world.store.save(cardsTranscript(cardsID(20), start: cardsDate(cardsDay1, "09:30:00"), [
        (100, 140, "Indigo kayak rental for the river trip."), (300, 330, "The kayak rental opens at nine."),
    ]))
    let current = Set(try await ConversationDay.read(cardsDay1, store: world.store, marks: TestMarks(), rules: .standard).spans.map(\.id))
    #expect(!Set(try cachedRows(world, cardsDay1).map(\.id)).isSubset(of: current), "no card was left behind")

    let probe = ScriptProbe()
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                            sync: { probe.requests.count >= 2 }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    let left = Set(try cachedRows(world, cardsDay1).map(\.id))
    #expect(left.isSubset(of: current), "cards of conversations that no longer exist: \(left.subtracting(current))")
    #expect(try cacheFileHolds(world, ferryWords).isEmpty, "the old card's text left in the file")
}

/// Round 2, M1: marking a recording Private in the app removes the text of every card drawn from it right
/// away (`ConversationCache.removeCards(nowPrivateUnder:)`), without waiting for a charge run, which may be
/// a locked one that cannot judge the marks at all. Other cards stay.
@Test func markingARecordingPrivateRemovesItsCardTextAtOnce() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(try !cacheFileHolds(world, ferryWords).isEmpty, "the card's text was never stored")

    marks.mark(cardsID(20))
    try await world.cache.removeCards(nowPrivateUnder: marks)
    #expect(try cachedRows(world, cardsDay1).allSatisfy { !$0.hasText || !$0.recordings.contains(cardsID(20)) })
    #expect(try cacheFileHolds(world, ferryWords).isEmpty, "text from the Private recording left in the file")
    // The day is no longer whole; the other cards are still shown.
    #expect(try await world.cache.days() == [cardsDay2])
    #expect(try await world.reader(marks: marks).cards(for: cardsDay1).cards.map(\.state.isReady) == [true, false, true])
    #expect(try await world.reader(marks: marks).cards(for: cardsDay2).cards.map(\.state.isReady) == [true])
    // Nothing is marked on day 2: removing again changes nothing.
    let rows = try cachedRows(world, cardsDay2)
    try await world.cache.removeCards(nowPrivateUnder: marks)
    #expect(try cachedRows(world, cardsDay2) == rows)
    // The next charge run stores the Private card and the day whole again.
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(try await world.cache.day(cardsDay1)?.conversations.map(\.isPrivate) == [false, true, false])
}

// MARK: M2. A recording with gaps between its pages

/// Round 2, M2: a recording's audio is shorter than the wall-clock time it spans when its pages have gaps,
/// so the recording gap is measured from where it ends on the wall clock. Here the first recording holds 50
/// minutes of audio over an hour (a minute between pages every five minutes) and the next starts 5 s after
/// it ends: one conversation.
@Test func aSplitRecordingWithPageGapsStaysOneConversation() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let first = cardsDate(cardsDay1, "10:00:00")
    let gaps: @Sendable (TimeInterval) -> Date = { first.addingTimeInterval($0 + ($0 / 300).rounded(.down) * 60) }
    // Talk every 290 s of audio; the last words end at 10:57:50 on the wall clock.
    let segments: [(TimeInterval, TimeInterval, String)] = (0..<11).map {
        (TimeInterval($0) * 290, TimeInterval($0) * 290 + 30, "Copper kettle planning, part \($0).")
    }
    try await world.store.save(cardsTranscript(cardsID(60), start: first, segments),
                               sourceRevision: RecordingRevision(start: first, duration: 3_000, revision: "r60"), wallClockAt: gaps)
    let second = cardsDate(cardsDay1, "11:00:05")
    try await world.store.save(cardsTranscript(cardsID(61), start: second, [(10, 40, "Copper kettle planning after the split."),
                                                                            (200, 230, "Copper kettle planning wraps up.")]),
                               sourceRevision: RecordingRevision(start: second, duration: 600, revision: "r61"), wallClockAt: nil)
    let cards = try await world.reader().cards(for: cardsDay1).cards
    #expect(cards.count == 1)
    #expect(cards.first?.sources.map(\.recordingID) == [cardsID(60), cardsID(61)])
}

// MARK: M3. A model busy for a moment

/// Round 2, M3: a model that throws (busy, or its assets not ready) is not an answer that could not be used.
/// The card is shown with extractive notes meanwhile and is written by the model on a later run. Before, it
/// was stored under the model's writer key, so no later run ever asked the model again.
@Test func aCardTheModelWasTooBusyForIsWrittenByTheModelLater() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    for error in [ModelError.rateLimited(retryAfter: nil), .unavailable("Apple's model is still downloading")] {
        let busy = ScriptedModelProvider(script: [.fail(error)])
        let outcome = try await world.generator(writer: ConversationWriter(provider: busy)).run(until: .distantFuture)
        #expect(outcome.needsAnotherRun, "\(error)")
        let cards = try await world.reader().cards(for: cardsDay1).cards
        #expect(cards.count == 3 && cards.allSatisfy { card in
            if case .ready(_, .extractive) = card.state { return true }
            return false
        })
    }
    let probe = ScriptProbe()
    #expect(try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe))).run(until: .distantFuture) == .finished)
    #expect(probe.requests.count == 4)
    #expect(try await world.cache.day(cardsDay1)?.conversations.allSatisfy { $0.engine == .onDeviceModel } == true)
}

/// Round 2, M3: a model that stays busy asks for charging runs within the retry limit, never once per wake.
@MainActor
@Test func aModelThatStaysBusyIsRetriedAFewTimesThenWaits() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let busy = ConversationWriter(provider: ScriptedModelProvider(script: [.fail(.rateLimited(retryAfter: nil))]))
    let box = RetryBox(), requests = CallCount()
    for _ in 0..<6 {
        await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                            retries: box.retries, cardsOutOfDate: { true },
                                            run: { progress in try await world.generator(writer: busy, progress: progress).run(until: .distantFuture) },
                                            request: { requests.call() })
    }
    #expect(requests.value == ConversationChargeRun.retryLimit)
}

// MARK: L1. Expiry right after transcription

/// Round 2, L1: when the charging task expires right after transcription saved new transcripts, the card
/// step asks for another charging run, within the retry limit, as an expiry during card work does. Only a
/// run-level transcription error skips without asking.
@MainActor
@Test func anExpiryRightAfterTranscriptionStillAsksForCardTime() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let box = RetryBox(), runs = CallCount(), requests = CallCount()
    func expired(after error: (any Error)?) async -> ConversationChargeStep {
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ConversationChargeRun.perform(afterTranscription: error, deadline: .distantFuture, store: world.store,
                                                       retries: box.retries, cardsOutOfDate: { true },
                                                       run: { _ in runs.call(); return .finished }, request: { requests.call() })
        }.value
    }
    #expect(await expired(after: TranscriptionWorkError.deadlineReached) == .skipped)
    #expect(requests.value == 0)
    #expect(await expired(after: nil) == .rescheduled)
    #expect(requests.value == 1)
    for _ in 0..<4 { _ = await expired(after: nil) }
    #expect(requests.value == ConversationChargeRun.retryLimit)
    #expect(runs.value == 0)
}

// MARK: L2. A day that has never been readable

/// Round 2, L2: a day that cannot be read and was never cached is not work the deadline path asks a run for;
/// the run skips it too.
@Test func aDayThatWasNeverReadableIsNotOutOfDate() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    try await world.store.save(cardsTranscript(cardsID(80), start: cardsDate("2026-12-03", "10:00:00"), [
        (0, 20, "A third day about the pewter clock."),
    ]))
    let file = world.library.appending(path: "recordings/\(recordFileName(cardsID(80)))")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
    await #expect(throws: (any Error).self) { try await world.store.daySnapshot("2026-12-03") }
    #expect(try await world.generator().needsWork() == false)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.generator().needsWork() == false)
}

// MARK: L3. Guards no test exercised

/// Round 2, L3a: a sync batch that starts after a card is stored stops the day before the next card goes to
/// the model (the gate before each write), not only before its commit.
@Test func aSyncBatchStartingBetweenCardsStopsBeforeTheNextRequest() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    // Day 2 (one card) is written whole first; the batch starts once day 1's first card is stored.
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                            sync: { ((try? cachedRows(world, cardsDay1)) ?? []).count >= 1 }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    #expect(probe.requests.count == 2, "a card went to the model while a sync batch ran")
    #expect(try cachedRows(world, cardsDay1).map(\.recordings) == [[cardsID(10)]])
}

/// Round 2, L3b: a recording marked Private while its own card is with the model keeps that card out: the
/// Private check right before the commit catches it, as the one before the write could not.
@Test func aPrivateMarkMadeWhileItsOwnCardIsWrittenKeepsThatCardOut() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    let probe = ScriptProbe()
    let sends = SendCounter()
    // The second request is day 1's first conversation, recording 10's.
    let provider = SendHookProvider(base: replyProvider(probe: probe)) { _ in
        if sends.next() == 2 { marks.mark(cardsID(10)) }
    }
    let outcome = try await world.generator(writer: ConversationWriter(provider: provider), marks: marks).run(until: .distantFuture)
    #expect(outcome == .privacyChanged)
    #expect(probe.requests.count == 2)
    #expect(try cachedRows(world, cardsDay1).allSatisfy { !$0.hasText || !$0.recordings.contains(cardsID(10)) })
}

/// Round 2, L3c: an extractive topic plays from the first passage that mentions it, here a later passage
/// than the conversation's first, so the anchor cannot be the conversation's start by accident.
@Test func anExtractiveTopicPlaysFromItsFirstMentionNotTheStart() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let passages: [(TimeInterval, TimeInterval, String)] = [
        (0, 20, "Good morning everyone, welcome back."), (60, 90, "Copper kettle repairs come first today."),
        (120, 150, "The copper kettle handle broke again."), (180, 210, "Copper kettle parts arrive on Monday."),
    ]
    try await world.store.save(cardsTranscript(cardsID(10), start: cardsDate(cardsDay1, "09:00:00"), passages))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let card = try #require(try await world.reader().cards(for: cardsDay1).cards.first)
    guard case .ready(let notes, .extractive) = card.state else { Issue.record("no extractive card"); return }
    #expect(card.firstPassage.offset == 0)
    let copper = try #require(notes.topics.first { $0.title == "Copper" }, "topics: \(notes.topics.map(\.title))")
    #expect(copper.anchor == PassageAnchor(recordingID: cardsID(10), offset: 60))
    for topic in notes.topics {
        let mention = try #require(passages.first { $0.2.lowercased().contains(topic.title.lowercased()) })
        #expect(topic.anchor.offset == mention.0, "\(topic.title)")
    }
}
