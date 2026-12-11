import Foundation
import PendantAssistant
import PendantAssistantStore
@testable import PendantConversations
import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 4a-1 end to end: to-dos pulled on charge over a real `TranscriptStore` and its passage index, with the
// real `assistant.sqlite3`, by a scripted on-device model and by the extractive engine. Items carry their
// sources; the owner's Keep and Dismiss survive regeneration and re-transcription; a changed day regenerates
// only its undecided suggestions; Private recordings never reach a request or a suggestion, before or after the
// fact; a locked wake or a sync batch writes nothing; a long day's last passage is read. Synthetic words only.

// MARK: Helpers

/// The store's passage reads as `TodoBook` sees them: the test copy of Keeper's `KeeperPassageIndex`.
struct TodoTestIndex: PassageIndexReading {
    let store: TranscriptStore

    func timeZone() async -> TimeZone { await store.timeZone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int, limit: Int) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(matchingAny: terms, days: days, offset: offset, limit: limit))
    }

    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        IndexedMentionRead(mentions: [], complete: true, generation: 0)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(ofRecording: id, ordinals: ordinals))
    }

    func versions(of recordingIDs: Set<String>) async -> [String: String] { await store.versions(of: recordingIDs) }

    static func read(_ results: TranscriptPassageResults) -> IndexedPassageRead {
        IndexedPassageRead(passages: results.passages.map {
            IndexedPassage(recordingID: $0.recordingID, ordinal: $0.ordinal, startOffset: $0.startOffset, endOffset: $0.endOffset,
                           day: $0.day, date: $0.date, text: $0.text, hash: $0.hash, sourceRevision: $0.sourceRevision,
                           version: $0.version, span: $0.span)
        }, complete: results.complete, generation: results.generation)
    }
}

/// IDs in order.
final class TodoTestIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> String { lock.withLock { count += 1; return "todo-\(count)" } }
}

/// An on-device model that answers each chunk from its own passages: every passage holding a cue becomes an
/// item quoting its first words, plus one item with a passage number never sent. It records every request.
final class TodoTestModel: TodoModelSource, @unchecked Sendable {
    enum Mode { case answer, refuse, busy, garbage }
    private let lock = NSLock()
    private var sent: [ModelRequest] = []
    var mode: Mode
    let cues: [String]

    init(_ mode: Mode = .answer, cues: [String] = ["need to", "will", "must", "remember to"]) {
        self.mode = mode
        self.cues = cues
    }

    var requests: [ModelRequest] { lock.withLock { sent } }

    func model() async -> ModelRef? { ModelRef(provider: "apple", model: "system") }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        let mode = lock.withLock { sent.append(request); return self.mode }
        let reply = Self.reply(to: request, cues: cues)
        return AsyncThrowingStream { continuation in
            continuation.yield(.answeredBy(ModelRef(provider: "apple", model: "system"), .onDevice))
            switch mode {
            case .answer:
                continuation.yield(.event(.text(reply)))
                continuation.yield(.event(.finished(.complete)))
                continuation.finish()
            case .refuse:
                continuation.yield(.event(.text("I can't help with that.")))
                continuation.yield(.event(.finished(.refused)))
                continuation.finish()
            case .busy:
                continuation.finish(throwing: ModelError.unavailable("Model assets are not ready"))
            case .garbage:
                continuation.yield(.event(.text("Sure, here are some to-dos")))
                continuation.yield(.event(.finished(.complete)))
                continuation.finish()
            }
        }
    }

    /// The numbered passages of the prompt, each answered when it holds a cue.
    static func reply(to request: ModelRequest, cues: [String]) -> String {
        let prompt = request.messages.map(\.text).joined()
        var items: [[String: Any]] = [["text": "Invented item", "passage": 999, "quote": "invented"]]
        for line in prompt.split(separator: "\n") {
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"), let number = Int(line[line.index(after: line.startIndex)..<close]) else {
                continue
            }
            let text = line[line.index(close, offsetBy: 2)...].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard cues.contains(where: { text.lowercased().contains($0) }) else { continue }
            let words = text.split(separator: " ").prefix(7).joined(separator: " ")
                .trimmingCharacters(in: .punctuationCharacters)
            items.append(["text": "Model: " + words, "passage": number, "quote": words])
        }
        let data = try! JSONSerialization.data(withJSONObject: ["todos": items])
        return String(decoding: data, as: UTF8.self)
    }
}

struct TodoWorld {
    let cards: CardsWorld
    let todos: AssistantStore
    let ids = TodoTestIDs()
    var store: TranscriptStore { cards.store }

    func generator(model: (any TodoModelSource)? = nil, marks: any PrivacyMarks = TestMarks(),
                   progress: ConversationProgress = ConversationProgress(), sync: @escaping @Sendable () async -> Bool = { false },
                   now: @escaping @Sendable () -> Date = { cardsDate(cardsDay2, "23:00:00") }) -> TodoGenerator {
        let ids = ids
        return TodoGenerator(store: store, todos: todos, marks: marks, model: model, activity: ConversationActivity(),
                             progress: progress, isSyncBatchRunning: sync, now: now, makeID: { ids.next() })
    }

    func book(marks: any PrivacyMarks = TestMarks()) async -> TodoBook {
        TodoBook(store: todos, index: TodoTestIndex(store: store), marks: marks, timeZone: await store.timeZone,
                 now: { cardsDate(cardsDay2, "23:00:00") })
    }
}

let todoHome = cardsID(10), todoSecret = cardsID(20), todoGarden = cardsID(30)

/// Day 1: a talk with three things to do, and one with a secret errand. Day 2: one thing to do.
func makeTodoWorld() async throws -> TodoWorld {
    let cards = try makeCardsWorld()
    try await cards.store.save(todoHomeTranscript())
    try await cards.store.save(cardsTranscript(todoSecret, start: cardsDate(cardsDay1, "13:00:00"), [
        (0, 20, "I must renew the synthetic secret passport."),
    ]))
    try await cards.store.save(cardsTranscript(todoGarden, start: cardsDate(cardsDay2, "09:00:00"), [
        (0, 20, "Good morning."),
        (30, 50, "Remember to water the tomatoes, I need to do it tonight."),
    ]))
    return TodoWorld(cards: cards, todos: AssistantStore(support: cards.support))
}

func todoHomeTranscript(plumber: String = "I need to call the plumber tomorrow about the leak.",
                        fence: String = "We will paint the fence on Saturday.") -> Transcript {
    cardsTranscript(todoHome, start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 30, "Morning everyone, the coffee is ready."),
        (60, 90, plumber),
        (120, 150, fence),
        (180, 200, "You must bring the ladder back."),
    ])
}

func todoTexts(_ todos: [Todo]) -> [String] { todos.map(\.text).sorted() }

// MARK: Pulling

@Test func theExtractiveEnginePullsToDosWithTheirSources() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let progress = ConversationProgress()
    #expect(try await world.generator(progress: progress).run(until: .distantFuture) == .finished)
    #expect(progress.committed > 0)
    let todos = try await world.todos.todos()
    #expect(todoTexts(todos) == ["I must renew the synthetic secret passport", "I need to call the plumber tomorrow about the leak",
                                 "Remember to water the tomatoes, I need to do it tonight", "We will paint the fence on Saturday",
                                 "You must bring the ladder back"])
    #expect(todos.allSatisfy { $0.state == .suggested && $0.origin == .extracted && $0.promptVersion == TodoExtraction.extractiveVersion })
    #expect(todos.allSatisfy { $0.modelID == nil && $0.sources.count == 1 })
    let plumber = try #require(todos.first { $0.text.contains("plumber") })
    #expect(plumber.day == cardsDay1)
    // "tomorrow", said on 1 December.
    #expect(plumber.due == TodoDue(day: cardsDay2))
    #expect(todos.first { $0.text.contains("fence") }?.due == TodoDue(day: "2026-12-05"))
    #expect(todos.first { $0.text.contains("tomatoes") }?.due == TodoDue(day: cardsDay2))
    // The source plays from the passage, as the passage index has it.
    let source = try #require(plumber.sources.first)
    #expect(source.recordingID == todoHome && source.ordinal == 1 && source.startOffset == 60 && source.endOffset == 90)
    let indexed = try #require(try await world.store.passages(ofRecording: todoHome, ordinals: 1...1).passages.first)
    #expect(source.passageHash == indexed.hash)
    #expect(source.sourceVersion == indexed.version)
    #expect(source.link == PassageLink(recordingID: todoHome, offset: 60))
    #expect(Set(try await world.todos.todoDays().map(\.day)) == [cardsDay1, cardsDay2])

    // A second run with nothing changed stores nothing.
    let again = ConversationProgress()
    #expect(try await world.generator(progress: again).run(until: .distantFuture) == .finished)
    #expect(again.committed == 0)
    #expect(try await world.todos.todos() == todos)
}

@Test func theModelsItemsAreCheckedAndKeepTheirSources() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let model = TodoTestModel()
    #expect(try await world.generator(model: model).run(until: .distantFuture) == .finished)
    let todos = try await world.todos.todos()
    #expect(!todos.isEmpty)
    // The invented item (a passage never sent) was dropped; every kept one quotes its passage.
    #expect(!todos.contains { $0.text == "Invented item" })
    #expect(todos.allSatisfy { $0.text.hasPrefix("Model: ") && $0.modelID == "apple/system" && $0.promptVersion == TodoExtraction.promptVersion })
    let plumber = try #require(todos.first { $0.text.contains("plumber") })
    #expect(plumber.sources.map(\.startOffset) == [60])
    #expect(plumber.due == TodoDue(day: cardsDay2))
    #expect(model.requests.allSatisfy { $0.feature == .reminders && $0.background })
    #expect(try await world.todos.todoDays().allSatisfy { $0.writer == "apple/system#todos-1" })
}

// MARK: The owner's decisions

@Test func keepAndDismissSurviveRegenerationAndReTranscription() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let book = await world.book()
    let first = try await world.todos.todos()
    let plumber = try #require(first.first { $0.text.contains("plumber") })
    let fence = try #require(first.first { $0.text.contains("fence") })
    let ladder = try #require(first.first { $0.text.contains("ladder") })
    try await book.accept(plumber.id)
    try await book.dismiss(fence.id)

    // The recording is re-transcribed: two passages read a little differently, and its version moves on.
    try await world.store.save(todoHomeTranscript(plumber: "I need to call the plumber tomorrow about the kitchen leak.",
                                                  fence: "We will paint the garden fence on Saturday."))
    #expect(try await world.generator().needsWork())
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let after = try await world.todos.todos()
    // The kept item is still there, once, as the owner kept it; the dismissed one did not come back.
    #expect(after.filter { $0.text.contains("plumber") }.map(\.id) == [plumber.id])
    #expect(try await world.todos.todo(plumber.id)?.state == .accepted)
    #expect(try await world.todos.todo(plumber.id)?.text == plumber.text)
    #expect(after.filter { $0.text.contains("fence") }.map(\.id) == [fence.id])
    #expect(try await world.todos.todo(fence.id)?.state == .dismissed)
    // The undecided one was pulled again, once; the other day was not touched.
    #expect(after.filter { $0.text.contains("ladder") }.map(\.state) == [.suggested])
    #expect(after.first { $0.text.contains("tomatoes") } == first.first { $0.text.contains("tomatoes") })

    // The kept item's passage changed: its source reads "source changed"; the undecided one's still quotes.
    let keptPlumber = try #require(try await world.todos.todo(plumber.id))
    let sources = await book.sources(of: keptPlumber)
    #expect(sources.map(\.content) == [.sourceChanged])
    #expect(sources.first?.link == PassageLink(recordingID: todoHome, offset: 60))
    let ladderNow = try #require(after.first { $0.text.contains("ladder") })
    #expect(ladderNow.text == ladder.text)
    #expect(await book.sources(of: ladderNow).map(\.content) == [.quote(ladderNow.sources[0].quote)])
}

@Test func aChangedDayRegeneratesOnlyItsUndecidedSuggestions() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let book = await world.book()
    let ladder = try #require(try await world.todos.todos().first { $0.text.contains("ladder") })
    try await book.editText(ladder.id, to: "Bring the ladder back to Rowan")
    // The ladder passage is gone from the new transcript and a new item appears.
    try await world.store.save(cardsTranscript(todoHome, start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 30, "Morning everyone, the coffee is ready."),
        (60, 90, "I need to call the plumber tomorrow about the leak."),
        (120, 150, "We will paint the fence on Saturday."),
        (200, 230, "I must order more paint."),
    ]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let texts = todoTexts(try await world.todos.todos())
    #expect(texts.contains("I must order more paint"))
    // The edited item stays, though its passage went.
    #expect(texts.contains("Bring the ladder back to Rowan"))
    #expect(!texts.contains("You must bring the ladder back"))
}

// MARK: Fallback

@Test func aRefusalAnUnusableAnswerOrABusyModelFallsBackToTheExtractiveEngine() async throws {
    for mode in [TodoTestModel.Mode.refuse, .garbage, .busy] {
        let world = try await makeTodoWorld()
        defer { try? FileManager.default.removeItem(at: world.cards.root) }
        let model = TodoTestModel(mode)
        let outcome = try await world.generator(model: model).run(until: .distantFuture)
        let expected: ConversationRunOutcome = mode == .busy ? .modelBusy : .finished
        #expect(outcome == expected, "\(mode)")
        let todos = try await world.todos.todos()
        #expect(todos.contains { $0.text == "I need to call the plumber tomorrow about the leak" }, "\(mode)")
        #expect(todos.allSatisfy { $0.promptVersion == TodoExtraction.extractiveVersion && $0.sources.count == 1 }, "\(mode)")
        let writers = Set(try await world.todos.todoChunks(onDay: cardsDay1).values)
        // A busy model is asked again by a later run; a refusal or an unusable answer is final for that chunk.
        let writer = mode == .busy ? TodoWriterKey.extractive : "apple/system#todos-1"
        #expect(writers == [writer], "\(mode)")
        if mode == .busy {
            model.mode = .answer
            #expect(try await world.generator(model: model).run(until: .distantFuture) == .finished)
            #expect(try await world.todos.todos().contains { $0.text.hasPrefix("Model: ") })
        }
    }
}

// MARK: Private recordings

@Test func aPrivateRecordingNeverReachesARequestOrASuggestion() async throws {
    for useModel in [true, false] {
        let world = try await makeTodoWorld()
        defer { try? FileManager.default.removeItem(at: world.cards.root) }
        let marks = TestMarks([todoSecret])
        let model = TodoTestModel()
        #expect(try await world.generator(model: useModel ? model : nil, marks: marks).run(until: .distantFuture) == .finished)
        let todos = try await world.todos.todos()
        #expect(!todos.isEmpty)
        #expect(!todos.contains { $0.sources.contains { $0.recordingID == todoSecret } || $0.text.contains("passport") })
        #expect(model.requests.count == (useModel ? 2 : 0))
        for request in model.requests {
            #expect(!requestText(request).contains("passport"))
            let expected: Set<String> = requestText(request).contains("tomatoes") ? [todoGarden] : [todoHome]
            #expect(request.sources == .recordings(expected))
        }
    }
}

@Test func aPrivateMarkAfterTheFactRemovesUndecidedSuggestionsAndKeepsDecidedOnesAsTimeOnly() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let book = await world.book()
    let plumber = try #require(try await world.todos.todos().first { $0.text.contains("plumber") })
    try await book.accept(plumber.id)

    let marks = TestMarks([todoHome])
    try await TodoPrivacy.removeSuggestionsNowPrivate(from: world.todos, marks: marks)
    let left = try await world.todos.todos()
    // Every undecided suggestion from the now-Private recording went; the kept one stays; other recordings' stay.
    #expect(!left.contains { $0.isUndecided && $0.sources.contains { $0.recordingID == todoHome } })
    #expect(left.contains { $0.id == plumber.id && $0.state == .accepted })
    #expect(left.contains { $0.text.contains("tomatoes") })
    #expect(left.contains { $0.text.contains("passport") })
    // Its source shows its time only, no quote.
    let keptPlumber = try #require(try await world.todos.todo(plumber.id))
    let privateBook = await world.book(marks: marks)
    let shown = await privateBook.sources(of: keptPlumber)
    #expect(shown.map(\.content) == [.timeOnly])
    // The next run does not pull them again.
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    #expect(!(try await world.todos.todos()).contains { $0.isUndecided && $0.sources.contains { $0.recordingID == todoHome } })
}

@Test func marksThatCannotJudgeRemoveEveryUndecidedSuggestion() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let kept = try #require(try await world.todos.todos().first)
    try await world.todos.setTodoState(kept.id, to: .accepted, at: cardsDate(cardsDay2, "23:30:00"))
    let (library, marks) = storedMarks(world.cards)
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    #expect(await marks.unavailable() != nil)
    try await TodoPrivacy.removeSuggestionsNowPrivate(from: world.todos, marks: marks)
    #expect(try await world.todos.todos().map(\.id) == [kept.id])
}

// MARK: Locked wakes and sync batches

@Test func aLockedWakeOrASyncBatchWritesNothing() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let (library, marks) = storedMarks(world.cards)
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    let progress = ConversationProgress()
    let locked = try await world.generator(marks: marks, progress: progress).run(until: .distantFuture)
    #expect(locked == .privacyUnknown)
    #expect(locked.needsAnotherRun)
    #expect(progress.committed == 0)
    // Not even the store's file was made.
    #expect(!FileManager.default.fileExists(atPath: world.todos.url.path))

    let flag = TestFlag(true)
    #expect(try await world.generator(sync: { flag.read() }).run(until: .distantFuture) == .stoppedForSync)
    #expect(!FileManager.default.fileExists(atPath: world.todos.url.path))
    // A batch that starts part way stops the run before its next commit.
    flag.set(false)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(!(try await world.todos.todos()).isEmpty)
}

@Test func anotherRunUnderWayIsNotJoined() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let activity = ConversationActivity()
    #expect(activity.begin())
    let generator = TodoGenerator(store: world.store, todos: world.todos, marks: TestMarks(), model: nil, activity: activity,
                                  isSyncBatchRunning: { false })
    #expect(try await generator.run(until: .distantFuture) == .alreadyRunning)
    activity.end()
    // The to-dos' lock is their own, never the cards'.
    #expect(TodoGenerator.activity !== ConversationActivity.shared)
}

// MARK: A long day

@Test func aLongDaysLastPassageIsRead() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    var segments = (0..<500).map { (TimeInterval($0) * 20, TimeInterval($0) * 20 + 15, "Passage \($0) is about the weather and the garden path.") }
    segments.append((10_200, 10_215, "Before I forget, I must book the vet for the cat."))
    try await cards.store.save(cardsTranscript(cardsID(50), start: cardsDate(cardsDay1, "06:00:00"), segments))
    let world = TodoWorld(cards: cards, todos: AssistantStore(support: cards.support))
    for model in [TodoTestModel(), nil] as [TodoTestModel?] {
        let fresh = TodoWorld(cards: cards, todos: AssistantStore(support: cards.root.appending(path: UUID().uuidString)))
        #expect(try await fresh.generator(model: model).run(until: .distantFuture) == .finished)
        let todos = try await fresh.todos.todos()
        #expect(todos.contains { $0.text.contains("book") && $0.sources.first?.startOffset == 10_200 }, "model \(model != nil)")
        if let model { #expect(model.requests.count > 1) }
    }
    // A deadline part way keeps every chunk already stored; the next run goes on from there.
    let early = ConversationProgress()
    let clock = SendCounter()
    let deadline = cardsDate(cardsDay2, "23:00:00")
    let stopped = try await world.generator(model: TodoTestModel(), progress: early,
                                            now: { clock.next() > 6 ? deadline : deadline.addingTimeInterval(-60) }).run(until: deadline)
    #expect(stopped == .deadlineReached)
    #expect(early.committed > 0)
    let partial = try await world.todos.todoChunks(onDay: cardsDay1).count
    #expect(partial > 0)
    #expect(try await world.generator(model: TodoTestModel()).run(until: .distantFuture) == .finished)
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).count > partial)
}

// MARK: The charging step

@MainActor
@Test func theToDoStepAsksForAnotherChargingRunOnlyWhenItShould() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let box = RetryBox()
    let requests = CallCount()
    // Transcription failed for the whole run: nothing, no request.
    #expect(await TodoChargeRun.perform(afterTranscription: CocoaError(.fileWriteOutOfSpace), deadline: .distantFuture, store: world.store,
                                        retries: box.retries, todosOutOfDate: { true }, run: { _ in .finished },
                                        request: { requests.call() }) == .skipped)
    #expect(requests.value == 0)
    // Past the deadline with to-dos out of date: another run, without pulling anything.
    #expect(await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantPast, store: world.store, retries: box.retries,
                                        todosOutOfDate: { true }, run: { _ in Issue.record("pulled past the deadline"); return .finished },
                                        request: { requests.call() }) == .rescheduled)
    #expect(requests.value == 1)
    // A locked wake asks again at most `retryLimit` times in a row.
    for _ in 1..<TodoChargeRun.retryLimit {
        _ = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                        todosOutOfDate: { true }, run: { _ in .privacyUnknown }, request: { requests.call() })
    }
    #expect(requests.value == TodoChargeRun.retryLimit)
    #expect(await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                        todosOutOfDate: { true }, run: { _ in .privacyUnknown },
                                        request: { requests.call() }) == .waiting)
    #expect(requests.value == TodoChargeRun.retryLimit)
    // A finished run starts the count again.
    #expect(await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                        todosOutOfDate: { false }, run: { _ in .finished }, request: { requests.call() }) == .finished)
    #expect(box.value == 0)
    // A real run through the step.
    let step = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                           todosOutOfDate: { true }, run: { _ in try await world.generator().run(until: .distantFuture) },
                                           request: { requests.call() })
    #expect(step == .finished)
    #expect(!(try await world.todos.todos()).isEmpty)
}
