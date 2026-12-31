import Foundation
import PendantAssistant
@testable import PendantAssistantStore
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
    /// Runs before each answer, with its request: a test changes the world while the model answers.
    var beforeAnswer: (@Sendable (ModelRequest) async -> Void)?

    init(_ mode: Mode = .answer, cues: [String] = ["need to", "will", "must", "remember to"]) {
        self.mode = mode
        self.cues = cues
    }

    var requests: [ModelRequest] { lock.withLock { sent } }

    func model() async -> ModelRef? { ModelRef(provider: "apple", model: "system") }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        let (mode, hook) = lock.withLock { () -> (Mode, (@Sendable (ModelRequest) async -> Void)?) in
            sent.append(request)
            return (self.mode, beforeAnswer)
        }
        let reply = Self.reply(to: request, cues: cues)
        return AsyncThrowingStream { continuation in
            let answering = Task {
                if let hook { await hook(request) }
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
            continuation.onTermination = { _ in answering.cancel() }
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
                   now: @escaping @Sendable () -> Date = { cardsDate(cardsDay2, "23:00:00") },
                   epoch: PrivacyEpoch? = nil) -> TodoGenerator {
        let ids = ids
        return TodoGenerator(store: store, todos: todos, marks: marks, model: model, activity: ConversationActivity(),
                             progress: progress, isSyncBatchRunning: sync, now: now, makeID: { ids.next() }, privacyEpoch: epoch)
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

/// Marks that answer "not Private" for `id` the first time they are asked about it and "Private" every time
/// after: the owner saves a mark on it while its day is being read.
final class MarkSavedWhileReadMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private let id: String
    private var asked = 0
    init(_ id: String) { self.id = id }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock { () -> Set<String> in
            guard ids.contains(id) else { return [] }
            asked += 1
            return asked == 1 ? [] : [id]
        }
    }
}

/// Marks that, the first time they are asked about `id`, answer as marks that cannot judge do (every recording
/// asked about is Private), and can judge every time after, with nothing Private: the marks become readable while
/// the day is read.
final class MarksJudgedOnlyAfterTheReadMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private let id: String
    private var asked = 0
    init(_ id: String) { self.id = id }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock { () -> Set<String> in
            guard ids.contains(id) else { return [] }
            asked += 1
            return asked == 1 ? ids : []
        }
    }
}

/// Marks with nothing Private that, once armed, move their privacy epoch every time they are asked, as a mark
/// saved and cleared again does: every answer is the same, but a commit checked against the epoch read before it
/// must not go through.
final class EpochMovingMarks: PrivacyMarks, @unchecked Sendable {
    let epoch = PrivacyEpoch()
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        if lock.withLock({ armed }) { epoch.advance() }
        return []
    }
}

/// Every to-do in `list` drawn from recording `id`.
func drawn(from id: String, _ list: [Todo]) -> [Todo] { list.filter { $0.sources.contains { $0.recordingID == id } } }

// MARK: Pulling

@Test func ordinaryThanksPreservePromisedFollowUpsAndTheirSources() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let id = cardsID(993)
    try await world.store.save(cardsTranscript(id, start: cardsDate(cardsDay2, "14:00:00"), [
        (0, 9, "Thanks for watching the kids. I will pay you on Friday."),
        (10, 18, "Welcome back! I'll pick up the prescription tomorrow."),
        (20, 30, "Previously on The Lighthouse, I will deliver the parcel."),
        (31, 35, "We'll be right back after lunch.")
    ]))
    // This day was already processed by the older rules, which missed “I'll”.
    // The next scheduled pass must check the stored day and its chunks again.
    let day = try await TodoDay.read(cardsDay2, store: world.store, marks: TestMarks())
    let previous = "extractive#todos-extractive-1"
    let now = cardsDate(cardsDay2, "22:00:00")
    for chunk in day.chunks {
        let prior = TodoChunkSuggestions(day: cardsDay2, chunk: chunk.fingerprint, writer: previous,
                                         modelID: nil, promptVersion: "todos-extractive-1", candidates: [], made: now)
        try await world.todos.storeTodoChunk(prior, makeID: { UUID().uuidString }, stillCurrent: { true })
    }
    let fingerprint = TodoDay.fingerprint(day.chunks, timeZone: day.timeZone)
    try await world.todos.finishTodoDay(TodoDayRecord(day: cardsDay2, fingerprint: fingerprint, writer: previous,
                                                      updated: now), stillCurrent: { true })
    #expect(try await world.generator().run(until: .distantFuture, onlyDays: [cardsDay2]) == .finished)
    let suggestions = drawn(from: id, try await world.todos.todos())
    #expect(suggestions.count == 2)
    #expect(suggestions.contains { $0.text.contains("pay you on Friday") })
    #expect(suggestions.contains { $0.text.contains("pick up the prescription") })
    #expect(!suggestions.contains { $0.text.contains("parcel") })
    #expect(try await world.generator().run(until: .distantFuture, onlyDays: [cardsDay2]) == .finished)
    #expect(drawn(from: id, try await world.todos.todos()) == suggestions)
}

@Test func recentPassGroupsClipsAndPreparesSuggestionsBeforeDailyNotes() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let reply = cardsID(992)
    try await world.store.save(cardsTranscript(reply, start: cardsDate(cardsDay2, "09:00:51"), [(0, 1, "Yes.")]))
    let days: Set<String> = [cardsDay2]
    #expect(try await world.cards.generator().run(until: .distantFuture, onlyDays: days) == .finished)
    #expect(try await world.generator().run(until: .distantFuture, onlyDays: days) == .finished)
    #expect(try await world.store.daysWithSummaries().isEmpty)
    #expect(try await world.cards.cache.days() == days)
    let recent = try await world.cards.reader().recent(on: cardsDay2)
    #expect(recent.count == 1)
    let item = try #require(recent.first)
    #expect(Set(item.passages.map(\.recordingID)) == [todoGarden, reply])
    #expect(item.notes != nil)
    let suggestions = try await world.todos.todos()
    #expect(!suggestions.isEmpty)
    #expect(suggestions.allSatisfy { $0.day == cardsDay2 && $0.isUndecided })
    #expect(try await world.cards.generator().run(until: .distantFuture, onlyDays: [cardsDay1]) == .finished)
    #expect(try await world.cards.cache.days() == [cardsDay1, cardsDay2])
}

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

/// Review round 1, C7 and C8: a model that stays busy is asked again on later runs, but a run in which it is still
/// busy stores nothing new and counts as no progress, so the charging step asks again at most `retryLimit` times;
/// and the suggestions the extractive engine stood in with keep their IDs.
@MainActor
@Test func aModelThatStaysBusyIsAskedAFewTimesThenWaitsAndKeepsItsSuggestions() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let busy = TodoTestModel(.busy)
    #expect(try await world.generator(model: busy).run(until: .distantFuture) == .modelBusy)
    let first = try await world.todos.todos()
    #expect(!first.isEmpty)
    let again = ConversationProgress()
    #expect(try await world.generator(model: busy, progress: again).run(until: .distantFuture) == .modelBusy)
    #expect(again.committed == 0)
    let second = try await world.todos.todos()
    #expect(second.map(\.id) == first.map(\.id))
    #expect(second.map(\.created) == first.map(\.created))
    #expect(second.map(\.text) == first.map(\.text))

    let box = RetryBox(), requests = CallCount()
    for _ in 0..<(TodoChargeRun.retryLimit + 2) {
        await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                    todosOutOfDate: { true },
                                    run: { progress in try await world.generator(model: busy, progress: progress).run(until: .distantFuture) },
                                    request: { requests.call() })
    }
    #expect(requests.value == TodoChargeRun.retryLimit)
    #expect(try await world.todos.todos().map(\.id) == first.map(\.id))
    // Once the model answers, its to-dos replace the stand-ins and the count starts again.
    busy.mode = .answer
    let answered = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                               todosOutOfDate: { true },
                                               run: { progress in try await world.generator(model: busy, progress: progress).run(until: .distantFuture) },
                                               request: { requests.call() })
    #expect(answered == .finished)
    #expect(box.value == 0)
    #expect(try await world.todos.todos().contains { $0.text.hasPrefix("Model: ") })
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

/// Review round 1, C1: a mark saved while a day is read (between the passages' check and the answer every later
/// check compares with) never lets the recording's passages through: the day is judged by one read of the marks,
/// and the next check sees the mark.
@Test func aMarkSavedWhileTheDayIsReadNeverLetsItsPassagesThrough() async throws {
    for useModel in [true, false] {
        let world = try await makeTodoWorld()
        defer { try? FileManager.default.removeItem(at: world.cards.root) }
        let model = TodoTestModel()
        let marks = MarkSavedWhileReadMarks(todoSecret)
        let outcome = try await world.generator(model: useModel ? model : nil, marks: marks).run(until: .distantFuture)
        #expect(outcome == .privacyChanged, "model \(useModel)")
        let stored = try await world.todos.todos()
        #expect(drawn(from: todoSecret, stored).isEmpty, "model \(useModel)")
        #expect(!stored.contains { $0.text.contains("passport") }, "model \(useModel)")
        #expect(!model.requests.contains { requestText($0).contains("passport") }, "model \(useModel)")
    }
}

/// Gemini review G1 (C1 the other way round): marks that could not judge while the day was read (so its passages
/// were all left out) and can judge after never let the run take the day for empty: its undecided suggestions and
/// its record stay.
@Test func marksThatCouldNotJudgeWhileTheDayWasReadNeverEmptyIt() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let before = try await world.todos.todos()
    let days = try await world.todos.todoDays()
    #expect(!drawn(from: todoHome, before).isEmpty)
    // The home recording is re-transcribed, so the day must be pulled again.
    try await world.store.save(todoHomeTranscript(fence: "We will paint the garden fence on Saturday."))
    let marks = MarksJudgedOnlyAfterTheReadMarks(todoHome)
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .privacyChanged)
    #expect(try await world.todos.todos() == before)
    #expect(try await world.todos.todoDays() == days)
}

/// Gemini review G2: when the writer changes (Apple's model is available now), a chunk's undecided suggestions are
/// replaced only once its new answer is committed: a run that reaches its deadline first leaves them as they were,
/// with their IDs.
@Test func aChunksSuggestionsStayUntilItsNewAnswerIsCommitted() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let before = try await world.todos.todos()
    let model = TodoTestModel()
    let clock = SendCounter()
    let deadline = cardsDate(cardsDay2, "23:00:00")
    let stopped = try await world.generator(model: model, now: { clock.next() > 2 ? deadline : deadline.addingTimeInterval(-60) })
        .run(until: deadline)
    #expect(stopped == .deadlineReached)
    #expect(model.requests.isEmpty)
    #expect(try await world.todos.todos() == before)
    // The next run replaces them with the model's, keeping the ID of each item it repeats.
    #expect(try await world.generator(model: model).run(until: .distantFuture) == .finished)
    #expect(try await world.todos.todos().contains { $0.text.hasPrefix("Model: ") })
}

// MARK: Stops part way (review round 1, C9)

/// The privacy epoch moved between the run's last check and a chunk's commit: the commit is refused inside its
/// transaction and nothing of the chunk is stored.
@Test func aChunkCommitAfterThePrivacyEpochMovedWritesNothing() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let marks = EpochMovingMarks()
    let model = TodoTestModel()
    model.beforeAnswer = { _ in marks.arm() }
    let outcome = try await world.generator(model: model, marks: marks, epoch: marks.epoch).run(until: .distantFuture)
    #expect(outcome == .privacyChanged)
    #expect(model.requests.count == 1)
    let stored = try await world.todos.todos()
    #expect(stored.isEmpty)
    #expect(try await world.todos.todoChunks(onDay: cardsDay2).isEmpty)
}

/// A recording marked Private while the model answers for its chunk: the check before the commit sees the mark and
/// the day stops; the day already pulled keeps its to-dos.
@Test func aMarkSavedWhileTheModelAnswersStopsTheDayBeforeItsCommit() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let marks = TestMarks()
    let model = TodoTestModel()
    model.beforeAnswer = { request in if requestText(request).contains("plumber") { marks.mark(todoHome) } }
    #expect(try await world.generator(model: model, marks: marks).run(until: .distantFuture) == .privacyChanged)
    let stored = try await world.todos.todos()
    #expect(drawn(from: todoHome, stored).isEmpty)
    #expect(!drawn(from: todoGarden, stored).isEmpty)
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).isEmpty)
}

/// A sync batch that starts while the model answers stops the run before the chunk's commit.
@Test func aSyncBatchStartedWhileTheModelAnswersStopsTheRun() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let flag = TestFlag(false)
    let model = TodoTestModel()
    model.beforeAnswer = { request in if requestText(request).contains("plumber") { flag.set(true) } }
    #expect(try await world.generator(model: model, sync: { flag.read() }).run(until: .distantFuture) == .stoppedForSync)
    let stored = try await world.todos.todos()
    #expect(drawn(from: todoHome, stored).isEmpty)
    #expect(!drawn(from: todoGarden, stored).isEmpty)
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).isEmpty)
}

/// A recording re-transcribed while the model answers for its chunk: the answer is not stored, the day is left for
/// the next run, and the run says the transcripts changed.
@Test func aRecordingReTranscribedWhileTheModelAnswersIsNotStored() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let store = world.store
    let model = TodoTestModel()
    model.beforeAnswer = { request in
        guard requestText(request).contains("plumber") else { return }
        try? await store.save(todoHomeTranscript(plumber: "I need to call the plumber on Monday about the leak."))
    }
    #expect(try await world.generator(model: model).run(until: .distantFuture) == .transcriptsChanged)
    let stored = try await world.todos.todos()
    #expect(drawn(from: todoHome, stored).isEmpty)
    #expect(!drawn(from: todoGarden, stored).isEmpty)
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).isEmpty)
    #expect(try await world.generator(model: model).needsWork())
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
    // Once the batch is over, the run goes on. (A batch that starts part way: `aSyncBatchStartedWhileTheModelAnswersStopsTheRun`.)
    flag.set(false)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(!(try await world.todos.todos()).isEmpty)
}

/// Mac verify of 29f6614, item 2: the to-do step has no `isProtectedDataAvailable` check. A locked iPhone reaches it in
/// one of two ways: marks that can't judge (above: `.privacyUnknown` before anything is read or written), or a store
/// whose file can't be opened while locked, as here. That store reads as unavailable; the step writes nothing, sets
/// nothing aside and records nothing but the retry count any step that stores nothing moves, and asks for another
/// charging run within the limit. Unlocked, the next run goes on.
@MainActor
@Test func aLockedToDoStoreWritesNothingAndAsksForAnotherRun() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let before = try await world.todos.todos()
    // New words to pull, then the iPhone locks: the file is there but can't be opened (SQLITE_CANTOPEN, 14).
    try await world.store.save(cardsTranscript(cardsID(91), start: cardsDate(cardsDay2, "18:00:00"), [
        (0, 20, "I need to buy the synthetic light bulbs."),
    ]))
    await world.todos.close()
    let bytes = try Data(contentsOf: world.todos.url)
    await world.todos.setStateReadFailure(14)
    let box = RetryBox(), requests = CallCount()
    let progress = ConversationProgress()
    let step = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                           todosOutOfDate: { true },
                                           run: { _ in try await world.generator(progress: progress).run(until: .distantFuture) },
                                           request: { requests.call() })
    #expect(step == .rescheduled)
    #expect(requests.value == 1 && box.value == 1)
    #expect(progress.committed == 0)
    // The same file, byte for byte, and nothing beside it.
    #expect(try Data(contentsOf: world.todos.url) == bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: world.todos.url.deletingLastPathComponent().path)
            == [AssistantStore.fileName])
    // Unlocked: everything is there, and the next run pulls the new words and starts the count again.
    await world.todos.setStateReadFailure(nil)
    #expect(try await world.todos.todos() == before)
    let unlocked = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                               retries: box.retries, todosOutOfDate: { true },
                                               run: { progress in try await world.generator(progress: progress).run(until: .distantFuture) },
                                               request: { requests.call() })
    #expect(unlocked == .finished)
    #expect(box.value == 0)
    #expect(todoTexts(try await world.todos.todos()).contains("I need to buy the synthetic light bulbs"))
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

// MARK: Segments that start together

/// Codex review (PR #62, P2): two segments with words may start at the same offset; the store saves them and the
/// passage index numbers them apart. Each is its own passage, so a thing to do said only in the second is pulled,
/// with the second's ordinal, end and digest as the index has them.
@Test func twoSegmentsStartingAtTheSameOffsetAreBothRead() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let id = cardsID(62)
    try await cards.store.save(cardsTranscript(id, start: cardsDate(cardsDay1, "10:00:00"), [
        (0, 10, "Good morning."),
        (0, 12, "I need to call the plumber tomorrow about the leak."),
    ]))
    let world = TodoWorld(cards: cards, todos: AssistantStore(support: cards.support))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let todos = try await world.todos.todos()
    let plumber = try #require(todos.first { $0.text.contains("plumber") })
    let source = try #require(plumber.sources.first)
    #expect(source.recordingID == id && source.ordinal == 1 && source.startOffset == 0 && source.endOffset == 12)
    let indexed = try #require(try await world.store.passages(ofRecording: id, ordinals: 1...1).passages.first)
    #expect(source.passageHash == indexed.hash)
}

// MARK: A chunk leaning on another day

/// Codex review of 8c9cc02 (PR #62, P2): a recording that spans midnight says the same thing on both days. The
/// newer day's chunk leaves it out as listed by the older day's suggestion, so it leans on the older day's chunk.
/// When the older day is re-transcribed without it, the newer day has already passed as unchanged in that run; the
/// older day's new start drops the newer day's chunk and record, and the run pulls the newer day again before it
/// ends, so the thing to do is listed from where it is still said.
@Test func aDayDroppedByAnOlderDayLaterInTheRunIsPulledAgainInThatRun() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let id = cardsID(63)
    let plumber = "I need to call the plumber tomorrow about the leak."
    let start = cardsDate(cardsDay1, "23:59:00")
    let world = TodoWorld(cards: cards, todos: AssistantStore(support: cards.support))
    // Only the older day is transcribed yet: it lists the plumber.
    try await cards.store.save(cardsTranscript(id, start: start, [(0, 20, plumber)]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    // The rest of the recording, after midnight, says it again: the newer day leans on the older day's suggestion.
    try await cards.store.save(cardsTranscript(id, start: start, [(0, 20, plumber), (120, 140, plumber)]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.todos.todos().filter { $0.text.contains("plumber") }.map(\.day) == [cardsDay1])
    #expect(Set(try await world.todos.todoDays().map(\.day)) == [cardsDay1, cardsDay2])
    // The older day is re-transcribed without it; the newer day's passage is as it was.
    try await cards.store.save(cardsTranscript(id, start: start, [(0, 20, "Good night."), (120, 140, plumber)]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let todos = try await world.todos.todos()
    let listed = try #require(todos.first { $0.text.contains("plumber") })
    #expect(listed.day == cardsDay2)
    #expect(listed.sources.first?.startOffset == 120)
    #expect(Set(try await world.todos.todoDays().map(\.day)) == [cardsDay1, cardsDay2])
    #expect(try await world.generator().needsWork() == false)
}

// MARK: A day that leaves the transcripts

/// Codex review (PR #62, P2): re-transcription moves a day's last passage to another day, so the transcript
/// store lists the day no more. The day is visited as empty: its undecided suggestions and records go, the owner's
/// decisions stay as they are. Marks that cannot judge stop the run first and leave it all exactly as it was.
@Test func aDayThatLeavesTheTranscriptsLosesItsUndecidedSuggestionsAndKeepsDecidedOnes() async throws {
    let cards = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: cards.root) }
    let id = cardsID(64)
    let start = cardsDate(cardsDay1, "23:59:00")
    let world = TodoWorld(cards: cards, todos: AssistantStore(support: cards.support))
    try await cards.store.save(cardsTranscript(id, start: start, [
        (0, 20, "I need to call the plumber tomorrow about the leak."),
        (30, 50, "We will paint the fence on Saturday."),
    ]))
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let fence = try #require(try await world.todos.todos().first { $0.text.contains("fence") })
    try await world.todos.setTodoState(fence.id, to: .accepted, at: cardsDate(cardsDay2, "08:00:00"))
    #expect(try await world.todos.todoDays().map(\.day) == [cardsDay1])
    // Re-transcribed: every word is now said after midnight, and nothing to do is said.
    try await cards.store.save(cardsTranscript(id, start: start, [(120, 140, "Good night.")]))
    #expect(!(try await world.store.daysNeedingSummary()).contains(cardsDay1))
    #expect(!(try await world.store.daysWithSummaries()).contains(cardsDay1))
    let before = try await world.todos.todos()

    // Marks that cannot judge: nothing is read or written, so no day is taken for gone.
    let (library, marks) = storedMarks(cards)
    try library.setPrivate(true, day: "2026-11-15", timeZone: .gmt)
    #expect(await marks.unavailable() != nil)
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .privacyUnknown)
    #expect(try await world.todos.todos() == before)
    #expect(try await world.todos.todoDays().map(\.day) == [cardsDay1])

    let progress = ConversationProgress()
    #expect(try await world.generator(progress: progress).run(until: .distantFuture) == .finished)
    #expect(progress.committed > 0)
    let after = try await world.todos.todos()
    #expect(!after.contains { $0.text.contains("plumber") })
    #expect(after.first { $0.id == fence.id } == before.first { $0.id == fence.id })
    #expect(!(try await world.todos.todoDays()).contains { $0.day == cardsDay1 })
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).isEmpty)
    #expect(try await world.generator().needsWork() == false)
    // A later run has nothing left to do there.
    let again = ConversationProgress()
    #expect(try await world.generator(progress: again).run(until: .distantFuture) == .finished)
    #expect(again.committed == 0)
}

// MARK: A suggestion whose chunk record went

/// Codex review (PR #62, P2): a Private mark on one recording of a mixed chunk removes that recording's
/// suggestions and the chunk's record; the other recording's suggestions stay listed. When that recording is then
/// re-transcribed without one of them, the next run finds their chunk gone by their own fingerprint, not by a
/// chunk record, and the suggestion no longer said goes; the ones still said are listed again.
@Test func aSuggestionLeftByAPurgedChunkGoesWhenItsPassageNoLongerSaysIt() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let day1 = try await world.todos.todos().filter { $0.day == cardsDay1 }
    // One chunk holds both of day 1's recordings.
    #expect(Set(day1.compactMap(\.sourceFingerprint)).count == 1)
    #expect(day1.contains { $0.text.contains("passport") } && day1.contains { $0.text.contains("plumber") })
    let marks = TestMarks([todoSecret])
    try await TodoPrivacy.removeSuggestionsNowPrivate(from: world.todos, marks: marks)
    #expect(try await world.todos.todoChunks(onDay: cardsDay1).isEmpty)
    #expect(try await world.todos.todos().contains { $0.text.contains("plumber") })
    // The home recording is re-transcribed without the plumber.
    try await world.store.save(todoHomeTranscript(plumber: "The weather was lovely all morning."))
    #expect(try await world.generator(marks: marks).run(until: .distantFuture) == .finished)
    let left = try await world.todos.todos()
    #expect(!left.contains { $0.text.contains("plumber") })
    #expect(!left.contains { $0.text.contains("passport") })
    #expect(left.contains { $0.text.contains("fence") } && left.contains { $0.text.contains("ladder") })
    #expect(try await world.generator(marks: marks).needsWork() == false)
}

// MARK: Sentences across pieces

/// Codex review (PR #62, P2): a passage longer than a chunk's budget is cut between its sentences, so the
/// extractive engine reads an action sentence whole, never the half before the cut.
@Test func theExtractiveEngineReadsAWholeSentenceFromAPassageCutInPieces() {
    let text = "We talked about the garden for a while. I must book the vet for the cat tomorrow."
    let passage = TodoPassage(recordingID: cardsID(65), ordinal: 0, startOffset: 0, endOffset: 30,
                              date: cardsDate(cardsDay1, "10:00:00"), text: text, hash: "h", recordingRevision: nil, sourceVersion: "v")
    let chunks = TodoExtraction.chunks([passage], budget: 48, digest: { $0 })
    #expect(chunks.flatMap(\.entries).count == 2)
    let found = chunks.flatMap { TodoGenerator.extractive($0, passages: [passage], timeZone: .gmt) }
    #expect(found.map(\.text) == ["I must book the vet for the cat tomorrow"])
    #expect(found.first?.due == TodoDue(day: cardsDay2))
}

/// Codex review (PR #62, P2): the extractive engine splits a passage into sentences by the same rule as due dates
/// and pieces (`TodoExtraction.sentences`), so an abbreviation's period ("Dr. Lee", "9 a.m. on Monday") never cuts
/// an action sentence short.
@Test func theExtractiveEngineKeepsAnAbbreviationInsideItsSentence() {
    let text = "I need to ask Dr. Lee about the refill tomorrow. The clinic opens at 9 a.m. on Monday."
    let passage = TodoPassage(recordingID: cardsID(66), ordinal: 0, startOffset: 0, endOffset: 30,
                              date: cardsDate(cardsDay1, "10:00:00"), text: text, hash: "h", recordingRevision: nil, sourceVersion: "v")
    let found = TodoExtraction.chunks([passage], digest: { $0 }).flatMap { TodoGenerator.extractive($0, passages: [passage], timeZone: .gmt) }
    #expect(found.map(\.text) == ["I need to ask Dr. Lee about the refill tomorrow"])
    #expect(found.first?.due == TodoDue(day: cardsDay2))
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

/// Review round 1, C10: while the transcript store waits for space (#36), the to-do step does no work and asks for
/// no charging run.
@MainActor
@Test func theToDoStepWaitsWhileTheTranscriptStoreWaitsForSpace() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    _ = await stubbedSpace(world.store, 64 << 20)
    await world.store.setCheckpoint { step in if step == "save.record.write" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) {
        try await world.store.save(cardsTranscript(cardsID(90), start: cardsDate(cardsDay1, "20:00:00"), [(0, 10, "Full disk.")]))
    }
    #expect(await world.store.isWaitingForSpace())
    let runs = CallCount(), requests = CallCount()
    let step = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store,
                                           retries: RetryBox().retries, todosOutOfDate: { true },
                                           run: { _ in runs.call(); return .finished }, request: { requests.call() })
    #expect(step == .skipped)
    #expect(runs.value == 0 && requests.value == 0)
}

/// Review round 1, C10: a step during which the transcript store started waiting for space asks for no charging run,
/// though it needs more.
@MainActor
@Test func aToDoStepThatEndsWaitingForSpaceAsksForNoChargingRun() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    _ = await stubbedSpace(world.store, 64 << 20)
    let store = world.store
    let requests = CallCount()
    let step = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: store, retries: RetryBox().retries,
                                           todosOutOfDate: { true }, run: { _ in
        await store.setCheckpoint { step in if step == "save.record.write" { throw POSIXError(.ENOSPC) } }
        do {
            try await store.save(cardsTranscript(cardsID(90), start: cardsDate(cardsDay1, "20:00:00"), [(0, 10, "Full disk.")]))
        } catch {}
        return .deadlineReached
    }, request: { requests.call() })
    #expect(await store.isWaitingForSpace())
    #expect(step == .waiting)
    #expect(requests.value == 0)
}

/// Review round 1, C10: a step that stores something and still needs more asks for another charging run every
/// time, its count staying at 0, so a backlog is worked through charge by charge; the step hands its progress to
/// the real run.
@MainActor
@Test func aToDoStepThatStoresSomethingKeepsAskingWhileThereIsMore() async throws {
    let world = try await makeTodoWorld()
    defer { try? FileManager.default.removeItem(at: world.cards.root) }
    let box = RetryBox(), requests = CallCount()
    for _ in 0..<(TodoChargeRun.retryLimit + 2) {
        let step = await TodoChargeRun.perform(afterTranscription: nil, deadline: .distantFuture, store: world.store, retries: box.retries,
                                               todosOutOfDate: { true },
                                               run: { progress in progress.recordCommit(); return .deadlineReached },
                                               request: { requests.call() })
        #expect(step == .rescheduled)
    }
    #expect(requests.value == TodoChargeRun.retryLimit + 2)
    #expect(box.value == 0)
    // A real run that stores the newest day, then reaches its deadline before the next.
    box.value = TodoChargeRun.retryLimit - 1
    let clock = SendCounter()
    let deadline = cardsDate(cardsDay2, "23:00:00")
    let real = await TodoChargeRun.perform(afterTranscription: nil, deadline: deadline, now: deadline.addingTimeInterval(-60),
                                           store: world.store, retries: box.retries, todosOutOfDate: { true },
                                           run: { progress in
        try await world.generator(progress: progress, now: { clock.next() > 3 ? deadline : deadline.addingTimeInterval(-60) })
            .run(until: deadline)
    }, request: { requests.call() })
    #expect(real == .rescheduled)
    #expect(box.value == 0)
    let stored = try await world.todos.todos()
    #expect(!drawn(from: todoGarden, stored).isEmpty)
    #expect(drawn(from: todoHome, stored).isEmpty)
}
