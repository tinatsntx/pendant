import CryptoKit
import Foundation
@testable import PendantConversations
import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 2a, review round 1 (PR #49): a locked or unreadable privacy state, the charging step's wake and retry
// rules, a day too busy for one run, torn cache reads, a Private mark made mid-run, and the low findings.
// Synthetic data only.

// MARK: Helpers

/// Real Private marks over the world's own Assistant Library, with an archive index that has never
/// published a scan, as on a charging run made while the iPhone is locked.
func storedMarks(_ world: CardsWorld) -> (library: AssistantLibrary, marks: StoredPrivacyMarks) {
    let library = AssistantLibrary(support: world.support)
    return (library, StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex()))
}

/// One conversation row as the cache file holds it, whole day or not.
struct RawCardRow: Equatable {
    let id: String
    let isPrivate: Bool
    let hasText: Bool
    let recordings: Set<String>
}

/// Every conversation row the cache file holds for `day`, read with a fresh connection.
func cachedRows(_ world: CardsWorld, _ day: String) throws -> [RawCardRow] {
    guard FileManager.default.fileExists(atPath: world.cache.url.path) else { return [] }
    let db = try SQLiteDatabase(url: world.cache.url, create: false)
    var rows: [RawCardRow] = []
    try db.query("SELECT id, is_private, title, summary, sources FROM conversations WHERE day = ? ORDER BY id", [day]) { row in
        let sources = (try? JSONDecoder().decode([ConversationSource].self, from: Data(SQLiteDatabase.text(row, 4).utf8))) ?? []
        rows.append(RawCardRow(id: SQLiteDatabase.text(row, 0), isPrivate: SQLiteDatabase.text(row, 1) == "1",
                               hasText: !SQLiteDatabase.text(row, 2).isEmpty || !SQLiteDatabase.text(row, 3).isEmpty,
                               recordings: Set(sources.map(\.recordingID))))
    }
    return rows
}

/// Counts calls from any thread.
final class SendCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

/// The name the transcript store gives a recording's file.
func recordFileName(_ id: String) -> String {
    SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
}

/// A provider that tells the test each time it is asked, before it answers.
struct SendHookProvider: ModelProvider {
    let base: ScriptedModelProvider
    let onSend: @Sendable (ModelRequest) -> Void
    var descriptor: ProviderDescriptor { base.descriptor }
    func models() async throws -> [ModelDescriptor] { try await base.models() }
    func availability() async -> ProviderAvailability { await base.availability() }
    func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        onSend(request)
        return base.send(request)
    }
}

/// The text a request carried.
func requestText(_ request: ModelRequest) -> String { request.messages.map(\.text).joined() + (request.system ?? "") }

/// A retry count kept in memory, as the app keeps it in its defaults.
@MainActor final class RetryBox {
    var value = 0
    var retries: ConversationRetries { ConversationRetries(count: { self.value }, setCount: { self.value = $0 }) }
}

/// Counts calls.
@MainActor final class CallCount {
    var value = 0
    func call() { value += 1 }
}

// MARK: 1. A locked run or an unknown privacy state leaves the cache alone

/// Round 1, finding 1: on a locked overnight run with any day marked, the archive index is not current, so
/// every recording reads as Private. That state is "unknown", not "confirmed Private": the run stops with a
/// distinct outcome that asks for another run, and every cached card stays exactly as it was (the reader
/// meanwhile fails closed).
@Test func aLockedChargeRunWithADayMarkLeavesTheCardsAlone() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let (library, marks) = storedMarks(world)
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    let before = try await cachedDays(world.support)
    #expect(before.count == 2)
    #expect(before.values.allSatisfy { $0.conversations.allSatisfy { $0.notes != nil } })

    // A day with no recordings is marked; the index has never published a scan (locked all night).
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    #expect(await marks.unavailable() != nil)
    let outcome = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(outcome == .privacyUnknown)
    #expect(outcome.needsAnotherRun)
    #expect(try await cachedDays(world.support) == before)
    // Meanwhile every card fails closed.
    let cards = try await world.reader(marks: marks).cards(for: cardsDay1).cards
    #expect(!cards.isEmpty && cards.allSatisfy { $0.state == .private })
    // Once the marks can judge again, the run goes on from the cards it kept.
    try library.unmarkDay("2026-11-15")
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(try await cachedDays(world.support) == before)
}

/// Round 1, finding 1: a marks file that cannot be read (damaged, or EPERM while the iPhone is locked) makes
/// every recording read as Private. It is unknown too, so the cache is left alone.
@Test func unreadablePrivateMarksLeaveTheCardsAlone() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let (library, marks) = storedMarks(world)
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    let before = try await cachedDays(world.support)
    #expect(before.count == 2)

    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    try Data("not the marks file".utf8).write(to: library.directory.appending(path: "private-marks.json"))
    #expect(throws: (any Error).self) { try library.loadPrivateMarks() }
    let outcome = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(outcome == .privacyUnknown)
    #expect(try await cachedDays(world.support) == before)
    #expect(try await world.reader(marks: marks).cards(for: cardsDay2).cards.map(\.state) == [.private])
}

// MARK: 2. The charging step's wake and retry rules

/// Round 1, finding 2a: while the transcript store waits for space (#36), the card step does no work and asks
/// for no wake.
@MainActor
@Test func cardsWaitWhileTheTranscriptStoreWaitsForSpace() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    _ = await stubbedSpace(world.store, 64 << 20)
    await world.store.setCheckpoint { step in if step == "save.record.write" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) {
        try await world.store.save(cardsTranscript(cardsID(90), start: cardsDate(cardsDay1, "20:00:00"), [(0, 10, "Full disk.")]))
    }
    #expect(await world.store.isWaitingForSpace())
    let runs = CallCount(), requests = CallCount()
    let step = await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                                   retries: RetryBox().retries, cardsOutOfDate: { true },
                                                   run: { _ in runs.call(); return .finished }, request: { requests.call() })
    #expect(step == .skipped)
    #expect(runs.value == 0 && requests.value == 0)
}

/// Round 1, finding 2a: a card step that keeps failing (a full cache disk, a cache that cannot be opened
/// while locked, an `Assistant Cache` path that is a file) asks for a charging run at most `retryLimit`
/// times in a row, never once per wake forever.
@MainActor
@Test func aFailingCardStepIsRetriedAFewTimesThenWaits() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let box = RetryBox(), requests = CallCount()
    for error in [ConversationCacheError.unavailable("locked"), .unavailable("full"), .unavailable("locked"),
                  .unavailable("locked"), .unavailable("locked")] {
        await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries, cardsOutOfDate: { true },
                                            run: { _ in throw error }, request: { requests.call() })
    }
    #expect(requests.value == ConversationChargeRun.retryLimit)
}

/// Round 1, finding 2a: runs that store something keep asking for more, however many it takes.
@MainActor
@Test func aCardStepThatMakesProgressKeepsAskingForMore() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let box = RetryBox(), requests = CallCount()
    for _ in 0..<6 {
        let step = await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                                       retries: box.retries, cardsOutOfDate: { true },
                                                       run: { progress in progress.recordCommit(); return .deadlineReached },
                                                       request: { requests.call() })
        #expect(step == .rescheduled)
    }
    #expect(requests.value == 6)
}

/// Round 1, finding 2b: no card work past the deadline or after a run-level transcription failure (the
/// deadline, another run, a full disk, a locked iPhone's missing permission).
@MainActor
@Test func noCardWorkAfterARunLevelTranscriptionFailureOrPastTheDeadline() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let failures: [any Error] = [TranscriptionWorkError.deadlineReached, TranscriptionWorkError.alreadyRunning,
                                 CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC), CocoaError(.fileReadNoPermission),
                                 POSIXError(.EPERM)]
    let runs = CallCount(), requests = CallCount()
    for failure in failures {
        let step = await ConversationChargeRun.perform(afterTranscription: failure, deadline: .distantFuture, store: world.store,
                                                       retries: RetryBox().retries, cardsOutOfDate: { true },
                                                       run: { _ in runs.call(); return .finished }, request: { requests.call() })
        #expect(step == .skipped, "\(failure)")
    }
    // Past the deadline nothing is generated; with every card up to date, nothing is asked for either.
    let now = cardsDate(cardsDay2, "23:00:00")
    for deadline in [now, now.addingTimeInterval(-1)] {
        let step = await ConversationChargeRun.perform(afterTranscription: nil, deadline: deadline, now: now, store: world.store,
                                                       retries: RetryBox().retries, cardsOutOfDate: { false },
                                                       run: { _ in runs.call(); return .finished }, request: { requests.call() })
        #expect(step == .finished)
    }
    #expect(runs.value == 0 && requests.value == 0)
}

/// Round 1, finding 2c: when the BGProcessingTask expires mid-generation (a cancellation), the step asks for
/// another charging run, as transcription's `KeeperChargingRun.perform` does, within the same retry limit.
@MainActor
@Test func anExpiredCardStepAsksForAnotherRun() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let box = RetryBox(), requests = CallCount()
    let step = await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                                   retries: box.retries, cardsOutOfDate: { true },
                                                   run: { progress in progress.recordCommit(); throw CancellationError() },
                                                   request: { requests.call() })
    #expect(step == .rescheduled)
    #expect(requests.value == 1)
    // Expiring every time before storing anything stops asking after the limit.
    for _ in 0..<5 {
        await ConversationChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries, cardsOutOfDate: { true },
                                            run: { _ in throw CancellationError() }, request: { requests.call() })
    }
    #expect(requests.value == 1 + ConversationChargeRun.retryLimit)
}

// MARK: 3. A day too busy for one run

/// Round 1, finding 3: a day with more conversations than fit before the deadline still gets its cards over
/// several runs, each run keeping what it finished, and an older day then gets its turn.
@Test func aBusyDayIsWrittenAcrossRunsAndOlderDaysGetTheirTurn() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    // The newest day has eight conversations, an hour apart; the older day has one.
    for index in 0..<8 {
        try await world.store.save(cardsTranscript(cardsID(100 + index), start: cardsDate(cardsDay2, String(format: "%02d:00:00", 8 + index)), [
            (0, 20, "Busy day conversation number \(index) about the cedar workshop."),
            (40, 60, "The cedar workshop needs item \(index) before Friday."),
        ]))
    }
    try await world.store.save(cardsTranscript(cardsID(200), start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 20, "An older day about the marble fountain."), (40, 60, "The marble fountain is cleaned on Sunday."),
    ]))
    let base = cardsDate(cardsDay2, "23:00:00")
    var ready: [Int] = []
    var finished = false
    for _ in 0..<12 {
        // Each run's clock moves a minute per read and its deadline is seven minutes out.
        let clock = TestClock(base, step: 60)
        let outcome = try await world.generator(now: { clock.read() }).run(until: base.addingTimeInterval(7 * 60))
        ready.append(try await world.reader().cards(for: cardsDay2).cards.filter(\.state.isReady).count)
        if outcome == .finished { finished = true; break }
    }
    #expect(finished, "the busy day never finished: ready cards per run \(ready)")
    #expect(ready.count >= 2 && ready[1] > ready[0], "the second run made no progress: \(ready)")
    #expect(try await world.reader().cards(for: cardsDay1).cards.map(\.state.isReady) == [true])
}

// MARK: 4. Torn reads

/// Round 1, finding 4: a day's conversations and topics are read in one read transaction, so a write from
/// another connection between the reads can never pair new conversation rows with old topic rows.
@Test func aCardReadNeverPairsNewConversationsWithOldTopics() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let url = world.cache.url
    await world.cache.setReadHook { step in
        guard step == "read.topics", let db = try? SQLiteDatabase(url: url, create: false) else { return }
        try? db.query("PRAGMA busy_timeout = 200") { _ in }
        do {
            try db.execute("BEGIN IMMEDIATE")
            try db.execute("UPDATE conversations SET title = 'Rewritten title'")
            try db.execute("UPDATE topics SET title = 'Rewritten topic'")
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
        }
    }
    let cards = try await world.reader().cards(for: cardsDay1).cards
    #expect(cards.count == 3)
    for card in cards {
        guard case .ready(let notes, _) = card.state else { Issue.record("\(card.id) not ready"); continue }
        #expect(!notes.topics.isEmpty)
        let rewritten = notes.title == "Rewritten title"
        #expect(notes.topics.allSatisfy { ($0.title == "Rewritten topic") == rewritten },
                "\(card.id): title \(rewritten ? "new" : "old") with topics \(notes.topics.map(\.title))")
    }
}

// MARK: 5. A Private mark made mid-run

/// Round 1, finding 5: a recording marked Private while its day is being written never reaches the model
/// afterwards, and nothing written from it is stored as not Private. The day is left for the next run, which
/// stores it as Private.
@Test func aPrivateMarkMadeMidRunStopsThatDaysWrite() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    let probe = ScriptProbe()
    let sends = SendCounter()
    // The second request is day 1's first conversation; while it is answered, the owner marks the
    // recording of day 1's third conversation Private.
    let provider = SendHookProvider(base: replyProvider(probe: probe)) { _ in
        if sends.next() == 2 { marks.mark(cardsID(30)) }
    }
    let outcome = try await world.generator(writer: ConversationWriter(provider: provider), marks: marks).run(until: .distantFuture)
    #expect(outcome.needsAnotherRun)
    for request in probe.requests {
        #expect(!requestText(request).contains("Saffron") && !requestText(request).contains("garden"))
    }
    #expect(try cachedRows(world, cardsDay1).allSatisfy { !$0.hasText || !$0.recordings.contains(cardsID(30)) })
    let raw = try Data(contentsOf: world.cache.url)
    #expect(raw.range(of: Data("Saffron".utf8)) == nil && raw.range(of: Data("garden".utf8)) == nil)
    // The next run stores it as Private.
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(try await world.reader(marks: marks).cards(for: cardsDay1).cards.map(\.state.isReady) == [true, true, false])
    #expect(try await world.cache.day(cardsDay1)?.conversations.last?.isPrivate == true)
}

// MARK: 6. Low findings

/// Round 1, finding 6a: a sync batch that starts while a conversation is being written keeps that card out
/// of the cache: the gate is read again right before each commit.
@Test func aSyncBatchStartingDuringAWriteKeepsThatCardOut() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                            sync: { !probe.requests.isEmpty }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    #expect(probe.requests.count == 1)
    #expect(try await world.cache.days().isEmpty)
    #expect(try cachedRows(world, cardsDay2).isEmpty)
    #expect(try await world.reader().cards(for: cardsDay2).state == .notGenerated)
}

/// Round 1, finding 6b: a day that cannot be read is skipped (logged without text) and older days still get
/// their cards; the run does not ask to be repeated for it.
@Test func anUnreadableDayIsSkippedAndOlderDaysStillGetCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    // Day 2's only transcript cannot be read now.
    let file = world.library.appending(path: "recordings/\(recordFileName(cardsID(40)))")
    #expect(FileManager.default.fileExists(atPath: file.path))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
    await #expect(throws: (any Error).self) { try await world.store.daySnapshot(cardsDay2) }

    for _ in 0..<2 {
        let outcome = try await world.generator().run(until: .distantFuture)
        #expect(outcome == .finished)
        #expect(!outcome.needsAnotherRun)
    }
    #expect(try await world.reader().cards(for: cardsDay1).cards.map(\.state.isReady) == [true, true, true])
}

/// Round 1, finding 6c: the cache overwrites what it deletes (`PRAGMA secure_delete`), so the text of a card
/// rewritten after its recording was marked Private is not left in the file's free pages.
@Test func aCardRewrittenAsPrivateLeavesNoTextInTheFile() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    let raw = try Data(contentsOf: world.cache.url)
    #expect(raw.range(of: Data("Cobalt".utf8)) != nil, "the card's text was never stored")
    marks.mark(cardsID(20))
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    let after = try Data(contentsOf: world.cache.url)
    for word in ["Cobalt", "cobalt", "ferry", "Ferry", "timetable", "island"] {
        #expect(after.range(of: Data(word.utf8)) == nil, "\(word) left in the file")
    }
}

/// Round 1, finding 6d: the recording-gap rule measures the gap between the recordings themselves (one's end
/// to the next one's start), not the silence between their words. A one-hour recording split with no gap
/// stays one conversation even when the talk paused for a few minutes across the split; recordings with a
/// real gap still split.
@Test func aSplitRecordingWithNoGapStaysOneConversation() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    for (day, gap) in [(cardsDay1, 0.0), (cardsDay2, 180.0)] {
        let first = cardsDate(day, "09:00:00")
        // Talk every five minutes for the hour; the last words end at 09:57:50.
        var segments: [(TimeInterval, TimeInterval, String)] = (0..<12).map {
            (TimeInterval($0) * 290, TimeInterval($0) * 290 + 30, "Hour-long walnut planning, part \($0).")
        }
        segments.append((3_440, 3_470, "Walnut planning goes on."))
        let a = day == cardsDay1 ? cardsID(60) : cardsID(70)
        let b = day == cardsDay1 ? cardsID(61) : cardsID(71)
        try await world.store.save(cardsTranscript(a, start: first, segments),
                                   sourceRevision: RecordingRevision(start: first, duration: 3_600, revision: "\(a)-r1"), wallClockAt: nil)
        // The next recording starts when the first ends (or `gap` later); its first words come 160 s in.
        let second = first.addingTimeInterval(3_600 + gap)
        try await world.store.save(cardsTranscript(b, start: second, [(160, 190, "Walnut planning after the split."),
                                                                      (400, 430, "Walnut planning wraps up.")]),
                                   sourceRevision: RecordingRevision(start: second, duration: 900, revision: "\(b)-r1"), wallClockAt: nil)
    }
    let joined = try await world.reader().cards(for: cardsDay1).cards
    #expect(joined.count == 1)
    #expect(joined.first?.sources.map(\.recordingID) == [cardsID(60), cardsID(61)])
    #expect(try await world.reader().cards(for: cardsDay2).cards.count == 2)
}

/// Round 1, finding 6d, at the segmenter: with the recordings' own times, the gap between recordings decides;
/// without them, a recording counts as ending with its last words and starting with its first.
@Test func theRecordingGapIsMeasuredBetweenRecordings() {
    let start = cardsDate(cardsDay1, "09:00:00")
    let one = cardsID(1), two = cardsID(2)
    let next = start.addingTimeInterval(3_600)
    // The talk pauses 290 s across the split: over the recording gap, under the silence gap.
    let passages = [spoken(one, start, 3_440, 30, "Before the split."), spoken(two, next, 160, 30, "After the split.")]
    let noGap = [one: DateInterval(start: start, duration: 3_600), two: DateInterval(start: next, duration: 900)]
    #expect(ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [], recordings: noGap).count == 1)
    let late = next.addingTimeInterval(180)
    let gapped = [spoken(one, start, 3_440, 30, "Before the split."), spoken(two, late, 160, 30, "After the split.")]
    let withGap = [one: DateInterval(start: start, duration: 3_600), two: DateInterval(start: late, duration: 900)]
    #expect(ConversationSegmenter.split(gapped, day: cardsDay1, privateRecordings: [], recordings: withGap).count == 2)
    // Unknown recording times fall back to the words: 290 s between them is a new conversation.
    #expect(ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: []).count == 2)
    // The silence gap still applies across a split with no gap.
    let quiet = [spoken(one, start, 2_900, 30, "Long before the split."), spoken(two, next, 160, 30, "After the split.")]
    #expect(ConversationSegmenter.split(quiet, day: cardsDay1, privateRecordings: [], recordings: noGap).count == 2)
}

/// Round 1, finding 6c: a day whose cards are removed leaves none of their text in the file's free pages.
/// Nothing is written over the freed space here, so only `PRAGMA secure_delete` clears it.
@Test func aRemovedDayLeavesNoTextInTheFile() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let words = ["Violet", "violet", "bicycle", "Bicycle", "workshop", "brakes"]
    let raw = try Data(contentsOf: world.cache.url)
    #expect(words.contains { raw.range(of: Data($0.utf8)) != nil }, "day 2's card text was never stored")
    try await world.cache.removeDays(notIn: [cardsDay1])
    #expect(try await world.cache.days() == [cardsDay1])
    let after = try Data(contentsOf: world.cache.url)
    for word in words {
        #expect(after.range(of: Data(word.utf8)) == nil, "\(word) left in the file")
    }
}

/// Round 1, finding 6c: the byte checks above pass on macOS whether or not the cache asks for it (the system
/// SQLite there already overwrites deleted rows), so this checks the cache's own connection turns it on and
/// keeps it on after a rebuild, whatever the platform's default.
@Test func theCacheOverwritesWhatItDeletes() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await world.cache.prepare()
    #expect(try await world.cache.secureDeleteSetting() == 1)
    try Data(repeating: 0x5a, count: 4_096).write(to: world.cache.url)
    let cache = ConversationCache(support: world.support)
    try await cache.prepare()
    #expect(try await cache.secureDeleteSetting() == 1)
}

/// Review of 664f204 (Codex r4881278513): when transcription finished but the deadline passed before card
/// work could start, nothing is generated, yet days whose cards are out of date still ask for a charging
/// run, within the same retry limit (transcription no longer needs one, so nothing else would).
@MainActor
@Test func aDeadlinePassedBeforeCardWorkStillAsksForARunWithinTheLimit() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let now = cardsDate(cardsDay2, "23:00:00")
    let box = RetryBox(), runs = CallCount(), requests = CallCount()
    let step = await ConversationChargeRun.perform(afterTranscription: nil, deadline: now.addingTimeInterval(-1), now: now,
                                                   store: world.store, retries: box.retries, cardsOutOfDate: { try await world.generator().needsWork() },
                                                   run: { _ in runs.call(); return .finished }, request: { requests.call() })
    #expect(step == .rescheduled)
    #expect(runs.value == 0 && requests.value == 1)
    for _ in 0..<4 {
        await ConversationChargeRun.perform(afterTranscription: nil, deadline: now, now: now, store: world.store, retries: box.retries, cardsOutOfDate: { try await world.generator().needsWork() },
                                            run: { _ in runs.call(); return .finished }, request: { requests.call() })
    }
    #expect(runs.value == 0)
    #expect(requests.value == ConversationChargeRun.retryLimit)
    // Once the cards are up to date, a deadline passed before card work asks for nothing.
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.generator().needsWork() == false)
    let upToDate = await ConversationChargeRun.perform(afterTranscription: nil, deadline: now, now: now, store: world.store,
                                                       retries: RetryBox().retries,
                                                       cardsOutOfDate: { try await world.generator().needsWork() },
                                                       run: { _ in runs.call(); return .finished }, request: { requests.call() })
    #expect(upToDate == .finished)
    #expect(requests.value == ConversationChargeRun.retryLimit)
}

/// Codex r4881410639 on becab24: a topic's `passage` from the model is checked before any arithmetic, so a
/// value like Int.min cannot trap. Any number outside the conversation's passages makes the answer unusable,
/// and the card falls back to extractive notes.
@Test(arguments: [Int.min, -1, 0, 3, Int.max])
func aTopicPassageOutsideTheConversationFallsBackWithoutCrashing(_ passage: Int) async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    // One conversation of two passages.
    try await world.store.save(cardsTranscript(cardsID(40), start: cardsDate(cardsDay2, "15:00:00"), [
        (0, 25, "Violet bicycle repair at the corner workshop."), (50, 75, "The bicycle chain and both brakes get replaced."),
    ]))
    let reply = #"{"title":"T","summary":"S","topics":[{"title":"Edge","passage":\#(passage)}]}"#
    let probe = ScriptProbe()
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(reply, probe: probe)))
        .run(until: .distantFuture)
    #expect(outcome == .finished)
    #expect(probe.requests.count == 1)
    let cards = try await world.reader().cards(for: cardsDay2).cards
    #expect(cards.count == 1)
    guard case .ready(let notes, let engine) = cards.first?.state else { Issue.record("no card written"); return }
    #expect(engine == .extractive && !notes.title.isEmpty)
}
