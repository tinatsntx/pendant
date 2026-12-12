import Foundation
import PendantAssistant
@testable import PendantAssistantStore
@testable import PendantConversations
import PendantModels
@testable import PendantTranscripts
import Testing

// Phase 4b-1 end to end: the morning recap and scheduled prompts over a real `TranscriptStore` and the real
// `assistant.sqlite3`, by a scripted on-device model and without one. A Private recording never reaches a request or
// an entry on either path; two triggers and a late transcript leave one updated entry per run; every wake adds one
// entry per due prompt and queues the next; a missed wake is caught up on open once, never announced; history reads
// the same after a reopen; a locked wake, a sync batch or a mark saved mid-run writes nothing. Synthetic words only.

// MARK: Helpers

/// The test's clock.
final class RecapClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ date: Date) { value = date }
    var now: Date { lock.withLock { value } }
    func set(_ date: Date) { lock.withLock { value = date } }
}

/// An on-device model that answers from the passages it is sent: a recap item for each passage holding a cue, and a
/// prompt answer citing passage 1. It records every request; a hook runs before each answer.
final class RecapTestModel: RecapModelSource, @unchecked Sendable {
    enum Mode { case answer, busy }
    private let lock = NSLock()
    private var sent: [ModelRequest] = []
    var mode: Mode
    let ready: Bool
    var beforeAnswer: (@Sendable () async -> Void)?

    init(_ mode: Mode = .answer, ready: Bool = true) {
        self.mode = mode
        self.ready = ready
    }

    var requests: [ModelRequest] { lock.withLock { sent } }
    var sentText: String { requests.map { ($0.system ?? "") + $0.messages.map(\.text).joined() }.joined(separator: "\n") }
    var sentRecordings: Set<String> {
        requests.reduce(into: Set<String>()) { ids, request in
            if case .recordings(let found) = request.sources { ids.formUnion(found) }
        }
    }

    func status() async -> AskModelStatus {
        ready ? .ready(AskDestination(locality: .onDevice, model: ModelRef(provider: "apple", model: "system"), modelName: "Apple"))
            : .unavailable("Needs iOS 26 or later")
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        let (mode, hook) = lock.withLock { () -> (Mode, (@Sendable () async -> Void)?) in
            sent.append(request)
            return (self.mode, beforeAnswer)
        }
        let reply = Self.reply(to: request)
        return AsyncThrowingStream { continuation in
            let answering = Task {
                if let hook { await hook() }
                continuation.yield(.answeredBy(ModelRef(provider: "apple", model: "system"), .onDevice))
                switch mode {
                case .answer:
                    continuation.yield(.event(.text(reply)))
                    continuation.yield(.event(.finished(.complete)))
                    continuation.finish()
                case .busy:
                    continuation.finish(throwing: ModelError.unavailable("Model assets are not ready"))
                }
            }
            continuation.onTermination = { _ in answering.cancel() }
        }
    }

    /// Each numbered line's passage text.
    static func numbered(_ request: ModelRequest) -> [(number: Int, text: String)] {
        let prompt = request.messages.map(\.text).joined()
        return prompt.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"),
                  let number = Int(line[line.index(after: line.startIndex)..<close]),
                  let open = line.firstIndex(of: "\"") else { return nil }
            return (number, String(line[line.index(after: open)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
    }

    static func reply(to request: ModelRequest) -> String {
        let lines = numbered(request)
        func words(_ text: String) -> String {
            text.split(separator: " ").prefix(7).joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
        }
        guard case .json = request.output else {
            guard let first = lines.first else { return "Nothing." }
            let quote = words(first.text)
            return "From your day: \(quote) [\(first.number) \"\(quote)\"]."
        }
        var items: [[String: Any]] = [["section": "todos", "text": "Invented", "passage": 999, "quote": "invented"]]
        for line in lines where ["need", "must", "will"].contains(where: { line.text.lowercased().contains($0) }) {
            items.append(["section": "todos", "text": "Model: " + words(line.text), "passage": line.number, "quote": words(line.text)])
        }
        return String(decoding: try! JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
    }
}

/// Marks that cannot judge now: a locked iPhone.
struct LockedRecapMarks: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { ids }
    func unavailable() async -> String? { "Keeper is still checking your recordings." }
}

let recapLate = cardsID(40)

struct RecapWorld {
    let cards: CardsWorld
    let recaps: AssistantStore
    let ids = TodoTestIDs()
    let clock: RecapClock
    var store: TranscriptStore { cards.store }
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    func generator(model: (any RecapModelSource)? = nil, marks: any PrivacyMarks = TestMarks(), background: Bool = true,
                   activity: ConversationActivity = ConversationActivity(), progress: ConversationProgress = ConversationProgress(),
                   sync: @escaping @Sendable () async -> Bool = { false }, epoch: PrivacyEpoch? = nil,
                   recaps: (any RecapStore)? = nil) -> RecapGenerator {
        let ids = ids, clock = clock
        return RecapGenerator(store: store, recaps: recaps ?? self.recaps, marks: marks, model: model, calendar: calendar,
                              background: background, activity: activity, progress: progress, isSyncBatchRunning: sync,
                              now: { clock.now }, makeID: { ids.next() }, privacyEpoch: epoch)
    }

    func book(marks: any PrivacyMarks = TestMarks()) -> RecapBook {
        let clock = clock, ids = ids
        return RecapBook(store: recaps, index: TodoTestIndex(store: store), marks: marks, calendar: calendar, now: { clock.now },
                         makeID: { "schedule-" + ids.next() })
    }

    /// The day's late transcript: a recording from the evening of 1 December, saved the next morning.
    func saveLateTranscript() async throws {
        try await store.save(cardsTranscript(recapLate, start: cardsDate(cardsDay1, "20:00:00"), [
            (0, 20, "I need to buy the garden hose."),
        ]))
    }
}

/// Day 1: a talk with things to do, and a secret errand. Day 2: the garden. Schedules saved on 1 December at 08:00,
/// so the first runs are due on 2 December.
func makeRecapWorld(prompts: [String] = ["What do I need to renew or call?"], recap: Bool = true,
                    saved: Date = cardsDate(cardsDay1, "08:00:00")) async throws -> RecapWorld {
    let todos = try await makeTodoWorld()
    let world = RecapWorld(cards: todos.cards, recaps: todos.todos, clock: RecapClock(saved))
    let book = world.book()
    if recap { try await book.addRecap() }
    for (index, prompt) in prompts.enumerated() {
        try await book.addPrompt(title: "Prompt \(index + 1)", prompt: prompt, hour: 7, minute: 0, coverage: .previousDay)
    }
    return world
}

func recapAt(_ day: String, _ time: String) -> Date { cardsDate(day, time) }

// MARK: Privacy on both paths

/// A mixed day: the Private recording's words never reach a request, an entry or the history, with Apple's model and
/// without it.
@Test(arguments: [true, false])
func aMixedDayLeavesThePrivateRecordingOutOnBothPaths(_ hasModel: Bool) async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let marks = TestMarks([todoSecret])
    let model = RecapTestModel(ready: hasModel)
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let result = try await world.generator(model: model, marks: marks).run(until: .distantFuture, trigger: .wake)
    #expect(result.outcome == .finished)
    #expect(result.ready.count == 2)
    #expect(result.ready.allSatisfy { $0.added && $0.notify })
    #expect(!model.sentText.contains("passport") && !model.sentText.contains("secret"))
    #expect(!model.sentRecordings.contains(todoSecret))
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 2)
    for entry in entries {
        #expect(!entry.body.recordings.contains(todoSecret))
        #expect(entry.coveredDay == cardsDay1 && entry.occurrence == cardsDay2)
        let words = entry.body.items.map(\.text).joined() + (entry.body.answer ?? "") + entry.body.offered.map(\.quote).joined()
        #expect(!words.contains("passport"))
    }
    let recap = try #require(entries.first { $0.kind == .recap })
    let prompt = try #require(entries.first { $0.kind == .prompt })
    #expect(recap.state == .ready)
    #expect(recap.body.items.contains { $0.text.contains("plumber") })
    if hasModel {
        #expect(!model.requests.isEmpty)
        #expect(model.requests.allSatisfy { $0.feature == .suggestions && $0.background })
        #expect(recap.writer == "apple/system#recap-1")
        #expect(prompt.state == .ready && prompt.body.citations.count == 1)
        #expect(prompt.body.citations.first?.source.recordingID == todoHome)
    } else {
        #expect(model.requests.isEmpty)
        #expect(recap.writer == RecapWriterKey.extractive(.recap) && recap.body.notices == [.simplerMethod])
        // iOS 18 to 25: the prompt says why and hands over to phrase search, offering only allowed passages.
        #expect(prompt.state == .noModel)
        #expect(prompt.body.noModelReason == "Needs iOS 26 or later")
        #expect(prompt.body.searchQuery == "need renew call")
        #expect(prompt.body.offered.allSatisfy { $0.recordingID == todoHome })
        #expect(!prompt.body.offered.isEmpty)
    }
    // The history shows the entries with nothing held back.
    let shown = try await world.book(marks: marks).history()
    #expect(shown.count == 2 && shown.allSatisfy { !$0.heldBack })
}

// MARK: One entry per run

/// A wake and an open on the same day, then a transcript saved late: one recap, updated to include it, and one result
/// per due prompt.
@Test func bothTriggersAndALateTranscriptLeaveOneUpdatedEntryPerRun() async throws {
    let world = try await makeRecapWorld(prompts: ["What do I need to call?", "What will we paint?"])
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let model = RecapTestModel()
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let wake = try await world.generator(model: model).run(until: .distantFuture, trigger: .wake)
    #expect(wake.ready.count == 3 && wake.ready.allSatisfy { $0.added && $0.notify })
    let first = try await world.recaps.recapEntries()
    #expect(first.count == 3)
    #expect(Set(first.map(\.scheduleID)).count == 3)

    world.clock.set(recapAt(cardsDay2, "07:30:00"))
    let open = try await world.generator(model: model, background: false).run(until: .distantFuture, trigger: .open)
    #expect(open.outcome == .finished && open.ready.isEmpty)
    #expect(try await world.recaps.recapEntries() == first)

    try await world.saveLateTranscript()
    world.clock.set(recapAt(cardsDay2, "08:00:00"))
    let late = try await world.generator(model: model, background: false).run(until: .distantFuture, trigger: .open)
    #expect(late.ready.count == 3)
    #expect(late.ready.allSatisfy { !$0.added && !$0.notify })
    let updated = try await world.recaps.recapEntries()
    #expect(updated.count == 3)
    #expect(Set(updated.map(\.id)) == Set(first.map(\.id)))
    let recap = try #require(updated.first { $0.kind == .recap })
    #expect(recap.body.recordings.contains(recapLate))
    #expect(recap.body.items.contains { $0.text.contains("garden hose") })
    // What made it first, and whether it waits to be announced, stay.
    #expect(recap.trigger == .wake && recap.notifyPending)
    #expect(recap.created == first.first { $0.kind == .recap }?.created)
    #expect(updated.filter { $0.kind == .prompt }.count == 2)
}

/// Two charging wakes with no transcription work: each adds one entry per due prompt and queues the next run.
@MainActor
@Test func twoWakesWithNoTranscriptionWorkEachAddOneEntryPerDuePromptAndQueueTheNext() async throws {
    let world = try await makeRecapWorld(prompts: ["What do I need to call?", "What will we paint?"], recap: false)
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let model = RecapTestModel()
    var queued: [Date?] = []
    var announced: [[RecapReady]] = []
    var requests = 0
    var streak = 0
    let retries = ConversationRetries(count: { streak }, setCount: { streak = $0 })
    func wake(_ date: Date) async -> ConversationChargeStep {
        world.clock.set(date)
        return await RecapChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, now: date, store: world.store,
                                            retries: retries,
                                            queueNext: { queued.append(try? await world.book().nextDue()) },
                                            recapsOutOfDate: { try await world.generator(model: model).needsWork() },
                                            run: { progress in
            try await world.generator(model: model, progress: progress).run(until: .distantFuture, trigger: .wake)
        }, ready: { announced.append($0) }, request: { requests += 1 })
    }
    #expect(await wake(recapAt(cardsDay2, "07:05:00")) == .finished)
    #expect(queued == [recapAt("2026-12-03", "07:00:00")])
    #expect(announced.count == 1 && announced[0].count == 2 && announced[0].allSatisfy(\.notify))
    #expect(try await world.recaps.recapEntries().count == 2)

    #expect(await wake(recapAt("2026-12-03", "07:05:00")) == .finished)
    #expect(queued == [recapAt("2026-12-03", "07:00:00"), recapAt("2026-12-04", "07:00:00")])
    #expect(announced.count == 2 && announced[1].count == 2 && announced[1].allSatisfy { $0.notify && $0.occurrence == "2026-12-03" })
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 4)
    #expect(Set(entries.map(\.occurrence)) == [cardsDay2, "2026-12-03"])
    // Nothing more to do: no extra charging request on top of the one queued.
    #expect(requests == 0)
    #expect(try await world.generator(model: model).needsWork() == false)
    // Count-only notification text, with no transcript words.
    let text = try #require(RecapWording.notification(for: announced[1]))
    #expect(text == "2 scheduled prompts are ready.")
}

/// No wake came: Keeper opening catches up every missed run in the window once, and announces none of them.
@MainActor
@Test func aMissedWakeIsCaughtUpOnOpenOnceWithoutNotification() async throws {
    let world = try await makeRecapWorld(prompts: [], saved: recapAt("2026-11-28", "08:00:00"))
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "12:00:00"))
    let caught = await RecapChargeRun.catchUp {
        try await world.generator(background: false).run(until: .distantFuture, trigger: .open)
    }
    let result = try #require(caught)
    #expect(result.ready.map(\.occurrence) == [cardsDay2, cardsDay1, "2026-11-30", "2026-11-29"])
    #expect(result.ready.allSatisfy { $0.added && !$0.notify })
    #expect(RecapWording.notification(for: result.ready) == nil)
    #expect(try await world.book().pendingAnnouncements().isEmpty)
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 4 && entries.allSatisfy { $0.trigger == .open && !$0.notifyPending })
    // Days with no recordings read as nothing to recap.
    #expect(entries.first { $0.occurrence == "2026-11-29" }?.state == .nothingToRecap)

    let again = await RecapChargeRun.catchUp {
        try await world.generator(background: false).run(until: .distantFuture, trigger: .open)
    }
    #expect(again?.ready.isEmpty == true)
    // A wake later the same day finds nothing new: no notification.
    world.clock.set(recapAt(cardsDay2, "13:00:00"))
    let wake = try await world.generator().run(until: .distantFuture, trigger: .wake)
    #expect(wake.ready.isEmpty)
    #expect(try await world.recaps.recapEntries() == entries)
}

@Test func historyReadsTheSameAfterAReopen() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let model = RecapTestModel()
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    _ = try await world.generator(model: model).run(until: .distantFuture, trigger: .wake)
    let before = try await world.recaps.recapEntries()
    let schedules = try await world.recaps.recapSchedules()
    await world.recaps.close()
    let reopened = AssistantStore(support: world.cards.support)
    #expect(try await reopened.recapEntries() == before)
    #expect(try await reopened.recapSchedules() == schedules)
    let again = try await world.generator(model: model, recaps: reopened).run(until: .distantFuture, trigger: .open)
    #expect(again.ready.isEmpty)
    #expect(try await reopened.recapEntries() == before)
}

/// A busy model: the recap is written extractively meanwhile, the run asks again, and the next run with the model
/// rewrites the same entry.
@Test func aBusyModelIsAskedAgainAndTheSameEntryIsRewritten() async throws {
    let world = try await makeRecapWorld(prompts: [])
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let progress = ConversationProgress()
    let busy = try await world.generator(model: RecapTestModel(.busy), progress: progress).run(until: .distantFuture, trigger: .wake)
    #expect(busy.outcome == .modelBusy)
    #expect(progress.committed == 0)
    let extractive = try #require(try await world.recaps.recapEntries().first)
    #expect(extractive.writer == RecapWriterKey.extractive(.recap))
    world.clock.set(recapAt(cardsDay2, "09:00:00"))
    let later = try await world.generator(model: RecapTestModel()).run(until: .distantFuture, trigger: .wake)
    #expect(later.outcome == .finished)
    #expect(later.ready.map(\.entryID) == [extractive.id] && later.ready.allSatisfy { !$0.added && !$0.notify })
    #expect(try await world.recaps.recapEntries().first?.writer == "apple/system#recap-1")
}

// MARK: Stops and privacy

@Test func aLockedWakeASyncBatchOrAMarkSavedMidRunWritesNothing() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let model = RecapTestModel()
    let locked = try await world.generator(model: model, marks: LockedRecapMarks()).run(until: .distantFuture, trigger: .wake)
    #expect(locked.outcome == .privacyUnknown && locked.ready.isEmpty)
    #expect(model.requests.isEmpty)
    #expect(try await world.generator(marks: LockedRecapMarks()).needsWork())

    let sync = try await world.generator(model: model, sync: { true }).run(until: .distantFuture, trigger: .wake)
    #expect(sync.outcome == .stoppedForSync && model.requests.isEmpty)

    let moving = EpochMovingMarks()
    moving.arm()
    let changed = try await world.generator(model: model, marks: moving, epoch: moving.epoch).run(until: .distantFuture, trigger: .wake)
    #expect(changed.outcome == .privacyChanged && changed.ready.isEmpty)

    let late = try await world.generator(model: model).run(until: recapAt(cardsDay2, "07:00:00"), trigger: .wake)
    #expect(late.outcome == .deadlineReached)
    #expect(try await world.recaps.recapEntries().isEmpty)
}

/// A charging run and a catch-up on open never write at once: the second finds the first running and leaves.
@Test func overlappingRunsNeverWriteTwice() async throws {
    let world = try await makeRecapWorld(prompts: [])
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let activity = ConversationActivity()
    let model = RecapTestModel()
    let second = RecapOutcomeBox()
    let opener = world.generator(background: false, activity: activity)
    model.beforeAnswer = { second.set(try? await opener.run(until: .distantFuture, trigger: .open)) }
    let first = try await world.generator(model: model, activity: activity).run(until: .distantFuture, trigger: .wake)
    #expect(first.ready.count == 1)
    #expect(second.value?.outcome == .alreadyRunning)
    #expect(try await world.recaps.recapEntries().count == 1)
}

final class RecapOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecapRunResult?
    var value: RecapRunResult? { lock.withLock { stored } }
    func set(_ result: RecapRunResult?) { lock.withLock { if stored == nil { stored = result } } }
}

/// A recording marked Private after its entries were written: their text drawn from it goes as the mark is saved,
/// the history hides it meanwhile, and the next run writes the entries again without it.
@Test func aPrivateMarkAfterTheFactRemovesTheTextAndTheNextRunLeavesItOut() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let marks = TestMarks([todoSecret])
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    _ = try await world.generator(model: RecapTestModel(), marks: marks).run(until: .distantFuture, trigger: .wake)
    #expect(try await world.recaps.recapEntryRecordings().contains(todoHome))

    marks.mark(todoHome)
    // Before the removal runs, the history already hides every line drawn from it.
    let hidden = try await world.book(marks: marks).history()
    #expect(hidden.allSatisfy { $0.heldBack })
    #expect(hidden.flatMap(\.items).allSatisfy { $0.text == nil })
    #expect(hidden.allSatisfy { $0.answer == nil })

    try await RecapPrivacy.removeTextNowPrivate(from: world.recaps, marks: marks)
    #expect(try await world.recaps.recapEntryRecordings().isEmpty)
    #expect(try await world.recaps.recapEntries().allSatisfy { $0.body.notices.contains(.privateRemoved) && $0.fingerprint.isEmpty })

    world.clock.set(recapAt(cardsDay2, "09:00:00"))
    let model = RecapTestModel()
    let again = try await world.generator(model: model, marks: marks).run(until: .distantFuture, trigger: .open)
    #expect(again.ready.count == 2 && again.ready.allSatisfy { !$0.added && !$0.notify })
    #expect(model.requests.isEmpty)
    let entries = try await world.recaps.recapEntries()
    #expect(entries.allSatisfy { $0.state == .nothingToRecap && $0.body.recordings.isEmpty })
}

// MARK: The charging step

@MainActor
@Test func theChargeStepQueuesTheNextRunWhateverHappensAfter() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    var queued = 0
    var ran = 0
    var requests = 0
    var streak = 0
    let retries = ConversationRetries(count: { streak }, setCount: { streak = $0 })
    func step(error: (any Error)? = nil, deadline: Date = .distantFuture, now: Date = recapAt(cardsDay2, "07:05:00"),
              outOfDate: Bool = true) async -> ConversationChargeStep {
        await RecapChargeRun.perform(afterTranscription: error, deadline: deadline, now: now, store: world.store, retries: retries,
                                     queueNext: { queued += 1 }, recapsOutOfDate: { outOfDate },
                                     run: { _ in ran += 1; return RecapRunResult(outcome: .finished, ready: []) },
                                     ready: { _ in }, request: { requests += 1 })
    }
    // Transcription failed: nothing is written, but the next run is still queued.
    #expect(await step(error: CocoaError(.fileReadNoPermission)) == .skipped)
    #expect(queued == 1 && ran == 0 && requests == 0)
    // Past the deadline with a run still missing: another charging run, at most `retryLimit` in a row.
    for attempt in 1...RecapChargeRun.retryLimit {
        #expect(await step(deadline: recapAt(cardsDay2, "07:00:00")) == .rescheduled, "attempt \(attempt)")
    }
    #expect(await step(deadline: recapAt(cardsDay2, "07:00:00")) == .waiting)
    #expect(requests == RecapChargeRun.retryLimit && ran == 0)
    // Past the deadline with nothing to do: finished, and the streak starts again.
    #expect(await step(deadline: recapAt(cardsDay2, "07:00:00"), outOfDate: false) == .finished)
    #expect(streak == 0)
    #expect(await step() == .finished && ran == 1)
    #expect(queued == RecapChargeRun.retryLimit + 4)
}

@Test func deletingHistoryDoesNotCreateAnotherRunOnOpenOrWake() async throws {
    let world = try await makeRecapWorld(recap: false)
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    _ = try await world.generator().run(until: .distantFuture, trigger: .wake)
    let first = try #require(try await world.recaps.recapEntries().first)
    try await world.book().deleteEntry(first.id)
    #expect(try await world.recaps.recapEntries().isEmpty)
    let caughtUp = try await world.generator(background: false).run(until: .distantFuture, trigger: .open)
    #expect(caughtUp.ready.isEmpty)
    #expect(try await world.recaps.recapEntries().isEmpty)
    try await world.saveLateTranscript()
    world.clock.set(recapAt("2026-12-03", "07:05:00"))
    _ = try await world.generator().run(until: .distantFuture, trigger: .wake)
    #expect(try await world.recaps.recapEntries().map(\.occurrence) == ["2026-12-03"])
}

@Test func editingAScheduledPromptKeepsTheOriginalQuestionInHistory() async throws {
    let world = try await makeRecapWorld(recap: false)
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    _ = try await world.generator().run(until: .distantFuture, trigger: .wake)
    let original = try #require(try await world.recaps.recapEntries().first)
    var schedule = try #require(try await world.book().schedules().first)
    schedule.title = "Garden"
    schedule.prompt = "What did we plant in the garden?"
    world.clock.set(recapAt(cardsDay2, "08:00:00"))
    try await world.book().update(schedule)
    _ = try await world.generator(background: false).run(until: .distantFuture, trigger: .open)
    #expect(try await world.recaps.recapEntry(original.id) == original)
    world.clock.set(recapAt("2026-12-03", "07:05:00"))
    _ = try await world.generator().run(until: .distantFuture, trigger: .wake)
    let entries = try await world.recaps.recapEntries()
    #expect(entries.map(\.prompt) == [schedule.prompt, original.prompt])
}

@Test func anAllPrivateDayStaysCurrentWithAnAvailableModel() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let marks = TestMarks([todoSecret, todoHome])
    let model = RecapTestModel()
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let wake = world.generator(model: model, marks: marks)
    _ = try await wake.run(until: .distantFuture, trigger: .wake)
    let first = try await world.recaps.recapEntries()
    try #require(first.count == 2 && first.allSatisfy { $0.state == .nothingToRecap })
    world.clock.set(recapAt(cardsDay2, "08:00:00"))
    #expect(try await wake.needsWork() == false)
    let open = try await world.generator(model: model, marks: marks, background: false).run(until: .distantFuture, trigger: .open)
    #expect(open.ready.isEmpty)
    let repeatWake = try await wake.run(until: .distantFuture, trigger: .wake)
    #expect(repeatWake.ready.isEmpty)
    #expect(try await world.recaps.recapEntries() == first)
    #expect(model.requests.isEmpty)
    try await world.saveLateTranscript()
    #expect(try await wake.needsWork())
    _ = try await wake.run(until: .distantFuture, trigger: .wake)
    let updated = try await world.recaps.recapEntries()
    #expect(Set(updated.map(\.id)) == Set(first.map(\.id)))
    #expect(updated.first { $0.kind == .recap }?.body.recordings.contains(recapLate) == true)
}

@Test func aPromptOnlyAnnouncesAfterTheBusyModelAnswers() async throws {
    let world = try await makeRecapWorld(recap: false)
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let busy = try await world.generator(model: RecapTestModel(.busy)).run(until: .distantFuture, trigger: .wake)
    #expect(busy.outcome == .modelBusy)
    #expect(RecapWording.notification(for: busy.ready) == nil)
    #expect(try await world.book().pendingAnnouncements().isEmpty)
    world.clock.set(recapAt(cardsDay2, "07:30:00"))
    let wake = world.generator(model: RecapTestModel())
    let retry = try await wake.run(until: .distantFuture, trigger: .wake)
    #expect(RecapWording.notification(for: retry.ready) == "1 scheduled prompt is ready.")
    let pending = try await world.book().pendingAnnouncements()
    try #require(pending.count == 1)
    try await world.book().markAnnounced([pending[0].entryID])
    let again = try await wake.run(until: .distantFuture, trigger: .wake)
    #expect(again.ready.isEmpty)
    #expect(try await world.book().pendingAnnouncements().isEmpty)
}

@Test func aNonGregorianPhoneFindsTranscriptsForBothKindsOfSchedule() async throws {
    let world = try await makeRecapWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    var phone = Calendar(identifier: .buddhist)
    phone.timeZone = world.calendar.timeZone
    let now = recapAt(cardsDay2, "07:05:00")
    let generator = RecapGenerator(store: world.store, recaps: world.recaps, marks: TestMarks([todoSecret]),
                                   model: RecapTestModel(ready: true), calendar: phone, background: true,
                                   activity: ConversationActivity(), isSyncBatchRunning: { false }, now: { now })
    let result = try await generator.run(until: .distantFuture, trigger: .wake)
    #expect(result.outcome == .finished)
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 2)
    let recap = try #require(entries.first { $0.kind == .recap })
    let prompt = try #require(entries.first { $0.kind == .prompt })
    #expect(recap.body.items.contains { $0.text.contains("plumber") })
    #expect(prompt.body.citations.first?.source.recordingID == todoHome)
    #expect(entries.allSatisfy { $0.occurrence == cardsDay2 && $0.coveredDay == cardsDay1 })
}

@Test func recapAndPromptUseThePhonesDayAcrossStorageDates() async throws {
    let cards = try makeCardsWorld(timeZone: .gmt)
    defer { try? FileManager.default.removeItem(at: cards.root) }
    // Los Angeles falls back on November 1. Its 25-hour day runs from 07:00Z to 08:00Z the next day.
    let first = "2026-11-01", second = "2026-11-02"
    let world = RecapWorld(cards: cards, recaps: AssistantStore(support: cards.support),
                           clock: RecapClock(recapAt(first, "20:00:00")))
    try await world.book().addRecap()
    try await world.book().addPrompt(title: "Evening", prompt: "Who do I need to call?", hour: 20, minute: 0, coverage: .sameDay)
    for (page, day, time, name) in [
        (10, first, "06:59:00", "yesterday"), (20, first, "07:00:00", "morning"),
        (30, second, "01:00:00", "afternoon"), (40, second, "04:00:00", "cutoff"),
        (50, second, "07:30:00", "evening"), (60, second, "08:00:00", "tomorrow"),
        (80, second, "02:00:00", "secret")
    ] {
        try await world.store.save(cardsTranscript(cardsID(page), start: recapAt(day, time), [
            (0, 20, "I need to call the \(name) team.")
        ]))
    }
    var phone = world.calendar
    phone.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let model = RecapTestModel()
    let now = recapAt(second, "15:05:00")
    let generator = RecapGenerator(store: world.store, recaps: world.recaps, marks: TestMarks([cardsID(80)]),
                                   model: model, calendar: phone, background: true, activity: ConversationActivity(),
                                   isSyncBatchRunning: { false }, now: { now })
    let result = try await generator.run(until: .distantFuture, trigger: .wake)
    #expect(result.outcome == .finished)
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 2)
    let recap = try #require(entries.first { $0.kind == .recap })
    let prompt = try #require(entries.first { $0.kind == .prompt })
    #expect(recap.body.recordings == Set([20, 30, 40, 50].map(cardsID)))
    #expect(Set(prompt.body.answerSources) == Set([cardsID(20), cardsID(30)]))
    #expect(model.sentText.contains("2026-11-01 17:00"))
    #expect(!model.sentRecordings.contains(cardsID(80)))
    #expect(!model.sentText.contains("secret"))
}

@Test func aZoneChangeRefreshesPromptTimesEvenWithTheSamePassages() async throws {
    let world = try await makeRecapWorld(prompts: [], recap: false, saved: recapAt(cardsDay1, "15:00:00"))
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    try await world.book().addPrompt(title: "Evening", prompt: "Who do I need to call?", hour: 20, minute: 0, coverage: .sameDay)
    let marks = TestMarks([todoSecret])
    let now = recapAt(cardsDay2, "04:05:00")
    world.clock.set(now)
    let original = world.generator(model: RecapTestModel(), marks: marks)
    let wake = try await original.run(until: .distantFuture, trigger: .wake)
    let first = try #require(wake.ready.first)
    var phone = world.calendar
    phone.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let model = RecapTestModel()
    let moved = RecapGenerator(store: world.store, recaps: world.recaps, marks: marks, model: model,
                               calendar: phone, background: false, activity: ConversationActivity(),
                               isSyncBatchRunning: { false }, now: { now })
    #expect(try await moved.needsWork())
    let refreshed = try await moved.run(until: .distantFuture, trigger: .open)
    #expect(refreshed.ready.map(\.entryID) == [first.entryID])
    #expect(model.sentText.contains("2026-12-01 01:01"))
    let pending = try await moved.needsWork()
    #expect(!pending)
}

@Test func aScheduledDayKeepsOriginalOrdinalsAcrossBothMidnights() async throws {
    let cards = try makeCardsWorld(timeZone: .gmt)
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
    // One recording crosses local midnight, another spans the two dates in the UTC index.
    try await cards.store.save(cardsTranscript(cardsID(10), start: recapAt(cardsDay1, "14:59:30"), [
        (0, 20, "Yesterday."), (30, 50, "Local midnight.")
    ]))
    try await cards.store.save(cardsTranscript(cardsID(20), start: recapAt(cardsDay1, "23:59:30"), [
        (0, 20, "Before storage midnight."), (30, 50, "After storage midnight.")
    ]))
    let day = try await TodoDay.read(cardsDay2, store: cards.store, marks: TestMarks(), in: tokyo)
    #expect(day.passages.map(\.text) == ["Local midnight.", "Before storage midnight.", "After storage midnight."])
    #expect(day.passages.map(\.ordinal) == [1, 0, 1])
    #expect(Set(day.versions.keys) == Set([cardsID(10), cardsID(20)]))
}

/// A later transcription can leave the same recording ID pointing at fewer pages. The original
/// input still matters after a reopen, even if the answer and recap only quoted another recording.
@Test(arguments: [true, false])
func recapHistoryChecksThePagesItActuallyUsed(_ hasModel: Bool) async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let world = RecapWorld(cards: cards, recaps: AssistantStore(support: cards.support),
                           clock: RecapClock(recapAt(cardsDay1, "08:00:00")))
    let library = AssistantLibrary(support: cards.support)
    let marks = StoredPrivacyMarks(library: library, transcripts: StoreSources(store: cards.store), archive: ArchivePageIndex())
    let first = recapAt(cardsDay1, "09:00:00"), second = recapAt(cardsDay1, "10:00:00")
    let shared = cardsID(5), shortened = cardsID(10)
    let plumber = cardsTranscript(shared, start: first, [(0, 20, "I need to call the plumber tomorrow.")])
    try await cards.store.save(plumber, sourceRevision: RecordingRevision(start: first, duration: 300, revision: "5:5:1"),
                               wallClockAt: nil)
    let words = hasModel ? "The cedar proposal was in the folder." : "I must send the cedar proposal."
    let full = cardsTranscript(shortened, start: second, [(1200, 1220, words)])
    try await cards.store.save(full, sourceRevision: RecordingRevision(start: second, duration: 1800, revision: "10:15:6"),
                               wallClockAt: nil)
    try await world.book(marks: marks).addRecap()
    try await world.book(marks: marks).addPrompt(title: "Plans", prompt: "What about the cedar proposal?",
                                                hour: 7, minute: 0, coverage: .previousDay)
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let generator = world.generator(model: RecapTestModel(ready: hasModel), marks: marks)
    let run = try await generator.run(until: .distantFuture, trigger: .wake)
    try #require(run.ready.count == 2)
    await world.recaps.close()
    let reopened = AssistantStore(support: cards.support)
    let book = RecapBook(store: reopened, index: TodoTestIndex(store: cards.store), marks: marks, calendar: world.calendar)
    let entries = try await reopened.recapEntries()
    let recap = try #require(entries.first { $0.kind == .recap })
    let prompt = try #require(entries.first { $0.kind == .prompt })
    try #require(recap.body.recordings.contains(shortened))
    #expect(recap.body.provenance?[shortened]?.revision == "10:15:6")
    #expect(prompt.body.provenance?[shortened]?.revision == "10:15:6")
    if hasModel {
        try #require(prompt.body.answerSources.contains(shortened))
        try #require(prompt.body.citations.map(\.source.recordingID) == [shared])
        try #require(recap.body.items.flatMap(\.sources).map(\.recordingID) == [shared])
    } else {
        try #require(prompt.body.offered.contains { $0.recordingID == shortened })
        try #require(recap.body.items.contains { $0.text.contains("cedar") })
    }

    let replacement = cardsTranscript(shortened, start: second, [(0, 20, "New public words.")])
    try await cards.store.save(replacement, sourceRevision: RecordingRevision(start: second, duration: 900, revision: "10:12:3"),
                               wallClockAt: nil)
    let before = try await book.history()
    #expect(before.count == 2 && before.allSatisfy { !$0.heldBack })
    try library.setPrivate(true, range: RecordingRange(device: "synthdev", session: 1, epoch: "epoch1",
        start: PagePosition(page: 13, packet: 0), end: PagePosition(page: 15, packet: PagePosition.endOfPage)))
    #expect(await marks.privateRecordings(among: [shared, shortened]).isEmpty)
    let history = try await book.history()
    #expect(history.count == 2 && history.allSatisfy { $0.heldBack })
    let lines = history.flatMap(\.items).compactMap(\.text)
    if hasModel {
        #expect(lines.isEmpty)
        #expect(history.allSatisfy { $0.answer == nil && $0.citations.isEmpty })
    } else {
        #expect(lines.contains { $0.contains("plumber") })
        #expect(!lines.contains { $0.contains("cedar") })
        let hiddenSources = (history.flatMap(\.offered) + history.flatMap(\.items).flatMap(\.sources))
            .filter { $0.source.recordingID == shortened }
        #expect(hiddenSources.allSatisfy { $0.content == .timeOnly })
        #expect(hiddenSources.allSatisfy { $0.source.quote.isEmpty })
    }

    try await RecapPrivacy.removeTextNowPrivate(from: reopened, marks: marks)
    await reopened.close()
    let saved = AssistantStore(support: cards.support)
    let cleaned = try await saved.recapEntries()
    #expect(cleaned.count == 2 && cleaned.allSatisfy { $0.body.notices.contains(.privateRemoved) && $0.fingerprint.isEmpty })
    #expect(cleaned.allSatisfy { !$0.body.recordings.contains(shortened) && $0.body.answer == nil })
    let remaining = try await saved.recapEntryRecordings()
    #expect(remaining == (hasModel ? Set<String>() : Set([shared])))
    #expect(cleaned.allSatisfy { $0.body.provenance?[shortened] == nil })

    // A queued cleanup for the old reading must spare an entry replaced with a public reading of the same ID.
    var pending = RecapRemoval(current: [])
    await pending.include(prompt.body, using: marks)
    try #require(pending.recordings == [shortened])
    var newer = prompt
    newer.body = RecapBody(answer: "New public words.", answerSources: [shortened])
    newer.body.provenance = [shortened: AskSourceProvenance(revision: "10:12:3", version: "new", span: nil)]
    try await saved.storeRecapEntry(newer, stillCurrent: { true })
    #expect(try await saved.removeRecapText(pending) == 0)
    #expect(try await saved.recapEntry(prompt.id)?.body == newer.body)
}

@Test func correctedPassageTimesRefreshExistingRecapsAndPrompts() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let world = RecapWorld(cards: cards, recaps: AssistantStore(support: cards.support),
                           clock: RecapClock(recapAt(cardsDay1, "08:00:00")))
    let book = world.book()
    try await book.addRecap()
    try await book.addPrompt(title: "Timing", prompt: "When did I mention the plumber?",
                             hour: 7, minute: 0, coverage: .previousDay)
    let start = recapAt(cardsDay1, "09:00:00")
    let transcript = cardsTranscript(cardsID(10), start: start, [(60, 80, "I need to call the plumber tomorrow.")])
    try await world.store.save(transcript)
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let firstModel = RecapTestModel()
    let first = world.generator(model: firstModel)
    let wake = try await first.run(until: .distantFuture, trigger: .wake)
    let ids = Set(wake.ready.map(\.entryID))
    try #require(ids.count == 2 && firstModel.sentText.contains("2026-12-01 09:01"))
    try await book.markAnnounced(ids)
    let current = try await first.needsWork()
    #expect(!current)

    // Same recording, day, words and audio offsets. Only the passage's wall clock changes.
    let corrected = recapAt(cardsDay1, "09:16:00")
    let day = try await TodoDay.read(cardsDay1, store: world.store, marks: TestMarks())
    var passage = try #require(day.passages.first)
    func fingerprint(_ input: TodoPassage) -> String {
        RecapFingerprint.entry(kind: .prompt, prompt: "When?", day: cardsDay1, timeZone: .gmt,
                               passages: [input], digest: TodoDay.sha256)
    }
    let original = fingerprint(passage)
    passage.date = corrected
    #expect(fingerprint(passage) != original)
    try await world.store.save(transcript, wallClockAt: { start.addingTimeInterval($0 + 900) })
    let model = RecapTestModel()
    let generator = world.generator(model: model)
    #expect(try await generator.needsWork())
    let refreshed = try await generator.run(until: .distantFuture, trigger: .wake)
    #expect(Set(refreshed.ready.map(\.entryID)) == ids)
    #expect(refreshed.ready.allSatisfy { !$0.added && !$0.notify })
    #expect(model.sentText.contains("2026-12-01 09:16"))
    let entries = try await world.recaps.recapEntries()
    #expect(entries.count == 2 && entries.allSatisfy { !$0.notifyPending })
    #expect(entries.flatMap(\.body.items).flatMap(\.sources).map(\.date) == [corrected])
    #expect(entries.flatMap(\.body.citations).map(\.source.date) == [corrected])
    let pending = try await generator.needsWork()
    #expect(!pending)
}

// Simulate an interrupted cleanup. The old reading remains hidden until a new run
// rebuilds it from the shorter, public transcript, even with identical words and times.
@Test func aNarrowerPublicReadingRefreshesHeldHistoryAfterMissedCleanup() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let world = RecapWorld(cards: cards, recaps: AssistantStore(support: cards.support),
                           clock: RecapClock(recapAt(cardsDay1, "08:00:00")))
    let library = AssistantLibrary(support: cards.support)
    let marks = StoredPrivacyMarks(library: library, transcripts: StoreSources(store: cards.store), archive: ArchivePageIndex())
    let book = world.book(marks: marks)
    try await book.addRecap()
    let start = recapAt(cardsDay1, "09:00:00")
    let id = cardsID(10)
    let transcript = cardsTranscript(id, start: start, [(60, 80, "I need to call the plumber tomorrow.")])
    try await world.store.save(transcript, sourceRevision: RecordingRevision(start: start, duration: 1800, revision: "10:15:6"),
                               wallClockAt: nil)
    world.clock.set(recapAt(cardsDay2, "07:05:00"))
    let generator = world.generator(model: RecapTestModel(), marks: marks)
    let wake = try await generator.run(until: .distantFuture, trigger: .wake)
    let first = try #require(wake.ready.first)
    try await book.markAnnounced([first.entryID])

    try await world.store.save(transcript, sourceRevision: RecordingRevision(start: start, duration: 900, revision: "10:12:3"),
                               wallClockAt: nil)
    try library.setPrivate(true, range: RecordingRange(device: "synthdev", session: 1, epoch: "epoch1",
        start: PagePosition(page: 13, packet: 0), end: PagePosition(page: 15, packet: PagePosition.endOfPage)))
    try #require(await marks.privateRecordings(among: [id]).isEmpty)
    let hidden = try #require(try await book.entry(first.entryID))
    try #require(hidden.heldBack && hidden.items.first?.text == nil)

    #expect(try await generator.needsWork())
    let refreshed = try await generator.run(until: .distantFuture, trigger: .open)
    #expect(refreshed.ready.map(\.entryID) == [first.entryID])
    #expect(refreshed.ready.allSatisfy { !$0.added && !$0.notify })
    let visible = try #require(try await book.entry(first.entryID))
    #expect(!visible.heldBack && visible.items.first?.text?.contains("plumber") == true)
    let saved = try #require(try await world.recaps.recapEntry(first.entryID))
    #expect(saved.body.provenance?[id]?.revision == "10:12:3")
    #expect(try await generator.needsWork() == false)
}
