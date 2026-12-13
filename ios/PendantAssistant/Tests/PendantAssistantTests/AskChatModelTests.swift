import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// Phase 3b-2 (docs/keeper-ai-design.md §2.3, §15): what the Ask screens show, tested over the real engine with
// the 3b-1 fakes (`AskTestSupport`). The app's views only draw `AskChatState`, so these checks cover the
// screens' logic on Linux. Synthetic data only.

/// Polls on the main actor, where the session runs, for up to three seconds.
@MainActor
private func waitFor(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

/// Waits up to three seconds for an asynchronous condition (a test store's state).
@MainActor private func waitForAsync(_ condition: @MainActor () async -> Bool) async -> Bool {
    for _ in 0..<300 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

/// Every state a session published, in order.
@MainActor
private final class Published {
    var states: [AskChatState] = []
}

@MainActor
private func observed(_ session: AskChatSession) -> Published {
    let published = Published()
    session.onChange = { published.states.append($0) }
    return published
}

// MARK: Streaming, Stop, Retry

/// Text streams in as it arrives (markers read "[n]"), Stop cancels the run's model stream, and the partial
/// answer shows as stopped with Retry. Retry asks the same stored question with the same scope again and
/// replaces the answer.
@Test @MainActor func streamingStopAndRetryShowAsTheChatExpects() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-27", ["The lantern budget is ninety coins."])
    let hanging = try world.engine(apple: [.text(#"So far: ninety [1 "lantern budget is ninety"]"#), .hang])
    let session = AskChatSession(engine: hanging)
    let published = observed(session)
    session.setScope(AskScope(dates: .last7Days))
    #expect(session.ask("What is the lantern budget?"))
    #expect(session.state.turns.count == 1)
    #expect(session.state.turns[0].phase == .searching)
    #expect(session.state.isRunning && !session.state.showsStarters)
    // A second question waits for the first.
    #expect(!session.ask("Another question?"))

    #expect(await waitFor { session.state.turns.first?.phase == .writing && session.state.turns.first?.text == "So far: ninety [1]" })
    #expect(session.state.turns[0].canStop && !session.state.turns[0].canRetry)
    #expect(session.state.chip == "On device · Apple on-device model")
    session.stop()
    await session.idle()

    let stopped = try #require(session.state.turns.first)
    #expect(stopped.phase == .stopped)
    #expect(stopped.text == "So far: ninety [1]")
    #expect(stopped.canRetry && !stopped.canStop)
    #expect(stopped.citations.count == 1)
    #expect(!session.state.isRunning)
    // Stop cancelled the run's model stream.
    #expect(await waitFor { world.probes.apple.cancellations >= 1 }, "Stop did not cancel the model's stream")
    #expect(published.states.contains { $0.turns.first?.phase == .writing })
    #expect(session.storedChatID == stopped.chatID)

    // Retry, on a screen whose engine now answers in full: the stored question and scope are asked again.
    let first = try #require(world.probes.apple.requests.first)
    let complete = try world.engine(apple: [.text(#"Ninety [1 "lantern budget is ninety"]."#), .finish])
    let again = AskChatSession(engine: complete, chatID: stopped.chatID)
    await again.load()
    #expect(again.state.turns.map(\.phase) == [.stopped])
    again.retry(stopped.id)
    #expect(again.state.turns[0].phase == .searching && again.state.turns[0].text.isEmpty)
    await again.idle()
    let retried = try #require(again.state.turns.first)
    #expect(again.state.turns.count == 1)
    #expect(retried.id == stopped.id && retried.scope == AskScope(dates: .last7Days))
    #expect(retried.phase == .complete && retried.text == "Ninety [1].")
    #expect(world.probes.apple.requests.count == 2)
    #expect(world.probes.apple.requests[1].messages == first.messages)
    #expect(await world.store.turn(stopped.id)?.answer?.state == .complete)
    #expect(await world.store.turns(inChat: stopped.chatID).count == 1)
}

/// A failure shows as an inline error under its question, with the partial text kept and Retry offered.
@Test @MainActor func aFailureShowsAnInlineErrorWithRetry() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("Half an answer"), .fail(.server(status: 500))])
    let session = AskChatSession(engine: engine)
    session.ask("What colour is the kite?")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    #expect(turn.phase == .failed(AskWording.failed(ModelError.server(status: 500))))
    #expect(turn.inlineError == AskWording.failed(ModelError.server(status: 500)))
    #expect(turn.text == "Half an answer")
    #expect(turn.canRetry && turn.notSaved == nil)
}

/// A turn that couldn't be saved says so and offers Retry; once the history can be written again, Retry asks
/// the same question with the same scope and saves it, in place of the unsaved turn.
@Test @MainActor func aTurnThatCouldNotBeSavedSaysSoAndRetrySavesIt() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    await world.store.setFailsWrites(true)
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let session = AskChatSession(engine: engine)
    session.setScope(AskScope(dates: .last30Days))
    session.ask("What colour is the kite?")
    await session.idle()
    let unsaved = try #require(session.state.turns.first)
    #expect(unsaved.phase == .complete && unsaved.text == "Blue [1].")
    #expect(unsaved.notSaved?.hasPrefix("Not saved") == true)
    #expect(unsaved.canRetry)
    #expect(session.storedChatID == nil)
    #expect(await world.store.chats().isEmpty)

    await world.store.setFailsWrites(false)
    session.retry(unsaved.id)
    await session.idle()
    #expect(session.state.turns.count == 1)
    let saved = try #require(session.state.turns.first)
    #expect(saved.notSaved == nil && saved.phase == .complete)
    #expect(saved.question == "What colour is the kite?" && saved.scope == AskScope(dates: .last30Days))
    let chats = await world.store.chats()
    #expect(chats.count == 1)
    #expect(session.storedChatID == chats.first?.id)
    #expect(await world.store.turns(inChat: saved.chatID).map(\.question) == ["What colour is the kite?"])
}

/// An answer with no citation Keeper could check is labelled "Not grounded in your recordings"; the label is
/// not repeated among the notices.
@Test @MainActor func anUngroundedAnswerIsLabelled() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("It is green."), .finish])
    let session = AskChatSession(engine: engine)
    session.ask("What colour is the kite?")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    #expect(turn.notGrounded)
    #expect(!turn.notices.contains(.notGrounded))
    #expect(AskNotice.notGrounded.text == "Not grounded in your recordings")
    // What the screen draws (Mac verify V2): the warning, once, and not as a notice.
    #expect(turn.content.notGrounded == "Not grounded in your recordings")
    #expect(turn.content.notices.isEmpty)

    // A grounded answer shows no warning.
    let grounded = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let checked = AskChatSession(engine: grounded)
    checked.ask("What colour is the kite?")
    await checked.idle()
    let answer = try #require(checked.state.turns.first)
    #expect(answer.content.notGrounded == nil)
    #expect(answer.content.citations.count == 1)
}

/// Notices show in Keeper's wording: the search isn't complete, marks can't be checked (and why), and
/// Private matches left out.
@Test @MainActor func noticesShowInKeepersWording() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.add(askID(11), day: "2026-11-29", ["Another kite is red."])
    world.index.complete = false
    world.marks.set([askID(11)])
    world.marks.setUnavailable("Keeper is still checking new recordings.")
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let session = AskChatSession(engine: engine)
    session.ask("Which kite?")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    #expect(turn.notices.contains(.searchIncomplete))
    #expect(turn.notices.contains(.marksUnavailable("Keeper is still checking new recordings.")))
    #expect(turn.notices.map(\.text).contains(AskWording.searchIncomplete))
    #expect(turn.notices.map(\.text).contains(AskWording.marksUnavailable("Keeper is still checking new recordings.")))
    // What the screen draws (Mac verify V3): every notice, in order, in Keeper's wording.
    #expect(turn.content.notices == turn.notices)
    #expect(turn.content.notices.map(\.text) == [AskWording.searchIncomplete,
                                                 AskWording.marksUnavailable("Keeper is still checking new recordings.")])
}

/// Review round 1 of PR #60, F11: "Matches in your Private recordings were left out." reaches the turn, from a
/// real Private match the marks could judge.
@Test @MainActor func aPrivateMatchLeftOutIsSaidUnderTheAnswer() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = PagedPhrases([PhraseHit(recordingID: askID(100), offset: 1, snippet: "Ghostly orchard private words."),
                                PhraseHit(recordingID: askID(200), offset: 5, snippet: "Ghostly orchard allowed words.")])
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let session = AskChatSession(engine: engine)
    session.ask("ghostly orchard")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    #expect(turn.notices.contains(.privateLeftOut))
    #expect(turn.notices.map(\.text).contains(AskWording.privateLeftOut))
    #expect(turn.results.map(\.recordingID) == [askID(200)])
    #expect(!String(describing: turn).contains("private words"))
}

/// With no model the chat explains why, the chip says so, and the matching passages are listed, each
/// playable at its passage.
@Test @MainActor func noModelExplainsAndListsPlayablePassages() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro words.", "The lantern budget is ninety coins."])
    let engine = try world.engine(apple: [.text("unused"), .finish], unavailable: "Needs iOS 26 or later")
    let session = AskChatSession(engine: engine)
    await session.load()
    #expect(session.state.model == .unavailable("Needs iOS 26 or later"))
    #expect(session.state.chip == "On device · No model here")
    session.ask("What is the lantern budget?")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    #expect(turn.noModelReason == "Needs iOS 26 or later")
    #expect(turn.text == AskWording.noModel("Needs iOS 26 or later"))
    #expect(turn.results.map(\.text) == ["The lantern budget is ninety coins."])
    #expect(turn.results.map(\.link) == [PassageLink(recordingID: askID(10), offset: 10)])
    // Each offered passage plays at its own passage (Mac verify V1).
    #expect(turn.content.results.map(\.link) == [.recording(PassageLink(recordingID: askID(10), offset: 10))])
    #expect(turn.content.results.map(\.result) == turn.results)
    #expect(turn.content.results.map { AskRoute.opening($0.link) } == [.passage(recordingID: askID(10), offset: 10)])
    #expect(turn.content.results.allSatisfy { $0.sourceLabel == nil })
    #expect(turn.phase == .complete && !turn.canRetry)
    #expect(world.probes.apple.requests.isEmpty && world.probes.offPhoneRequests == 0)
}

// MARK: Citations

/// Tapping a citation opens the exact `Destination.passage(recordingID:offset:)` of its passage: the recording
/// it came from at the passage's start.
@Test @MainActor func aCitationTapOpensItsPassage() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro.", "Middle.", "Then the canoe is red.", "Outro."])
    let engine = try world.engine(apple: [.text(#"Red [1 "canoe is red"]."#), .finish])
    let session = AskChatSession(engine: engine)
    session.ask("What colour is the canoe?")
    await session.idle()
    let turn = try #require(session.state.turns.first)
    let citation = try #require(turn.citations.first)
    let passage = try #require(try await world.index.passages(ofRecording: askID(10), ordinals: 2...2).passages.first)
    #expect(turn.link(forCitation: 1) == PassageLink(recordingID: askID(10), offset: passage.startOffset))
    #expect(turn.link(forCitation: 1) == citation.link)
    #expect(turn.link(forCitation: 1)?.offset == 20)
    #expect(turn.link(forCitation: 2) == nil)
    // The tap path the chat screen uses (Mac verify V1): its row's link, then the Ask tab's route.
    let row = try #require(turn.content.citations.first)
    #expect(turn.content.citations.count == 1)
    #expect(row.citation == citation)
    #expect(row.link == .recording(PassageLink(recordingID: askID(10), offset: 20)))
    #expect(row.link.passage == PassageLink(recordingID: askID(10), offset: 20))
    #expect(row.sourceLabel == nil)
    #expect(AskRoute.opening(row.link) == .passage(recordingID: askID(10), offset: 20))
}

/// Mac verify V1: every route to a passage keeps its exact recording and offset.
@Test func aPassageRouteKeepsItsRecordingAndOffset() {
    let link = PassageLink(recordingID: askID(12), offset: 1234.5)
    #expect(AskRoute.playing(link) == .passage(recordingID: askID(12), offset: 1234.5))
    #expect(AskRoute.playing(link) != .passage(recordingID: askID(12), offset: 0))
}

// MARK: Starters and templates

/// Every starter chip and "Summarize…" template asks through the same engine path as a typed question:
/// stored with its question, search words and default scope, searched, and answered by the model.
@Test @MainActor func everyStarterAndTemplateAsksThroughTheEnginePath() async throws {
    #expect(AskPrompts.starters.count >= 3 && AskPrompts.summaries.count >= 3)
    for prompt in AskPrompts.all {
        let world = AskWorld()
        let words = prompt.searchText.split(separator: " ").map(String.init)
        let speech = prompt.id == "agreed-this-week" ? "I will send the estimate on Friday." : "Synthetic talk: \(words.joined(separator: " ")) here."
        world.index.add(askID(10), day: world.today, [speech])
        let engine = try world.engine(apple: [.text("An answer."), .finish])
        let session = AskChatSession(engine: engine)
        #expect(session.state.showsStarters)
        #expect(session.ask(prompt), "\(prompt.id)")
        await session.idle()
        let turn = try #require(session.state.turns.first, "\(prompt.id)")
        #expect(turn.question == prompt.question && turn.scope == prompt.scope, "\(prompt.id)")
        let stored = try #require(await world.store.turn(turn.id), "\(prompt.id) was not stored")
        #expect(stored.question == prompt.question, "\(prompt.id)")
        #expect(stored.searchQuestion == prompt.searchText, "\(prompt.id)")
        #expect(stored.scope == prompt.scope, "\(prompt.id)")
        #expect(world.probes.apple.requests.count == 1, "\(prompt.id) did not reach the model")
        #expect(world.probes.offPhoneRequests == 0)
        #expect(!session.state.showsStarters)
    }
}

/// A chip uses the scope controls' scope when the owner set one; a typed question always does.
@Test @MainActor func chipsAndTypedQuestionsUseTheScopeControls() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: world.today, ["We agreed to paint the shed."])
    let engine = try world.engine(apple: [.text("Painting."), .finish])
    let session = AskChatSession(engine: engine)
    let chosen = AskScopeChoice(dates: .day("2026-11-30"), person: "  Maria ").scope
    session.setScope(chosen)
    session.ask(AskPrompts.starters[0])
    await session.idle()
    #expect(session.state.turns.last?.scope == chosen)
    session.ask("What did we agree?")
    await session.idle()
    #expect(session.state.turns.last?.scope == chosen)
    let stored = await world.store.turns(inChat: try #require(session.storedChatID))
    #expect(stored.map(\.scope) == [chosen, chosen])
}

// MARK: History

/// A stored chat reads back in order; a question Keeper never answered (closed meanwhile) offers Retry.
@Test @MainActor func aStoredChatLoadsWithItsTurns() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let first = try #require(await collect(engine.ask("What colour is the kite?")).turn)
    let unanswered = AskTurn(id: "late", chatID: first.chatID, position: 1, question: "And the canoe?", scope: AskScope(), asked: Date())
    try await world.store.addQuestion(unanswered, newChat: nil)

    let session = AskChatSession(engine: engine, chatID: first.chatID)
    await session.load()
    #expect(session.state.turns.map(\.question) == ["What colour is the kite?", "And the canoe?"])
    #expect(session.state.turns[0].phase == .complete && session.state.turns[0].citations.count == 1)
    #expect(session.state.turns[1].phase == .failed(AskChatWording.unanswered) && session.state.turns[1].canRetry)
    #expect(!session.state.showsStarters)
    #expect(session.state.chip == "On device · Apple on-device model")
}

/// Streaming text never shows half a citation marker.
@Test func streamingTextHidesMarkersUntilTheyAreComplete() {
    #expect(AskStreamingText.display(#"Blue [1 "kite is blue"] and"#) == "Blue [1] and")
    #expect(AskStreamingText.display(#"Blue [1 "kite is"#) == "Blue ")
    #expect(AskStreamingText.display("Blue [") == "Blue ")
    #expect(AskStreamingText.display("Plain text.") == "Plain text.")
    #expect(AskStreamingText.display(#"[2 "a"] then [x] done"#) == "[2] then [x] done")
}

// MARK: Scope controls

/// The scope controls produce the engine's request scope.
@Test func scopeControlsProduceTheRequestScope() {
    #expect(AskScopeChoice().scope == AskScope())
    #expect(AskScopeChoice(dates: .today).scope == AskScope(dates: .today))
    #expect(AskScopeChoice(dates: .last7Days).scope == AskScope(dates: .last7Days))
    #expect(AskScopeChoice(dates: .last30Days).scope == AskScope(dates: .last30Days))
    #expect(AskScopeChoice(dates: .day("2026-11-05")).scope == AskScope(dates: .custom(from: "2026-11-05", through: "2026-11-05")))
    #expect(AskScopeChoice(dates: .range(from: "2026-11-20", through: "2026-11-05")).scope
            == AskScope(dates: .custom(from: "2026-11-05", through: "2026-11-20")))
    #expect(AskScopeChoice(dates: .allDays, person: " Maria ").scope == AskScope(dates: .allDays, person: "Maria"))
    #expect(AskScopeChoice(dates: .allDays, person: "   ").scope.person == nil)
    #expect(AskScopeChoice(dates: .last7Days, person: "Maria").label == "Last 7 days · named Maria")
    // A stored scope reads back into the same controls.
    for scope in [AskScope(), AskScope(dates: .today, person: "Ana"), AskScope(dates: .custom(from: "2026-11-01", through: "2026-11-01")),
                  AskScope(dates: .custom(from: "2026-11-01", through: "2026-11-09"))] {
        #expect(AskScopeChoice(scope).scope == scope)
    }
    let zone = TimeZone(identifier: "America/Chicago")!
    let lateEvening = ISO8601DateFormatter().date(from: "2026-12-02T03:30:00Z")!
    #expect(AskDateChoice.dayName(lateEvening, zone: zone) == "2026-12-01")
    #expect(AskDateChoice.dayName(lateEvening, zone: askZone) == "2026-12-02")
}

// MARK: Stars

/// A star on a now-Private recording lists its time only, with no text; a changed passage lists its time and
/// that it changed; an allowed one lists its text. Each plays from its passage.
@Test func starRowsShowTextOnlyWhenAllowed() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.add(askID(20), day: "2026-11-29", ["The canoe is red."])
    world.index.add(askID(30), day: "2026-11-29", ["The boat is green."])
    let stars = AskStars(history: world.store, index: world.index, marks: world.marks, now: { askNoon("2026-11-30") })
    for id in [askID(10), askID(20), askID(30)] {
        try await stars.star(try #require(try await world.index.passages(ofRecording: id, ordinals: 0...0).passages.first))
    }
    world.marks.set([askID(20)])
    world.index.replace(askID(30), ordinal: 0, text: "The boat is purple.")
    let rows = try await stars.list().map(AskStarRow.init)
    let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.link.recordingID, $0) })
    let privateRow = try #require(byID[askID(20)])
    #expect(privateRow.text == nil && privateRow.note == nil && !privateRow.changed)
    #expect(!String(describing: privateRow).contains("canoe"))
    let changed = try #require(byID[askID(30)])
    #expect(changed.text == nil && changed.changed && changed.note == AskChatWording.starChanged)
    let allowed = try #require(byID[askID(10)])
    #expect(allowed.text == "The kite is blue." && allowed.note == nil)
    #expect(allowed.link == PassageLink(recordingID: askID(10), offset: 0))
    #expect(privateRow.date == askNoon("2026-11-29"))
}

// MARK: Dictation

/// The mic dictates only on this iPhone: it is off, saying why, without permission or an on-device recognizer.
@Test func dictationIsOnDeviceOnlyAndSaysWhyWhenOff() {
    #expect(AskDictationAvailability.decide(speech: .allowed, microphone: .allowed, recognizerExists: true, onDevice: true,
                                            language: "English") == .ready)
    #expect(AskDictationAvailability.decide(speech: .notAsked, microphone: .notAsked, recognizerExists: true, onDevice: true,
                                            language: "English").isReady)
    let notOnDevice = AskDictationAvailability.decide(speech: .allowed, microphone: .allowed, recognizerExists: true, onDevice: false,
                                                      language: "Spanish")
    #expect(!notOnDevice.isReady)
    #expect(notOnDevice.reason?.contains("Spanish") == true)
    #expect(!AskDictationAvailability.decide(speech: .allowed, microphone: .allowed, recognizerExists: false, onDevice: true,
                                             language: "English").isReady)
    #expect(AskDictationAvailability.decide(speech: .denied, microphone: .allowed, recognizerExists: true, onDevice: true,
                                            language: "English").reason?.contains("Speech recognition is off") == true)
    #expect(AskDictationAvailability.decide(speech: .allowed, microphone: .denied, recognizerExists: true, onDevice: true,
                                            language: "English").reason?.contains("Microphone access is off") == true)
}

// MARK: Review round 1 of PR #60

/// A history whose reads wait until released, to hold a screen mid-load or a Retry mid-read.
actor GatedAskStore: AskHistoryStore {
    enum Gate: Sendable { case turn, turnsInChat, addQuestion }
    let inner: MemoryAskStore
    let gate: Gate
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: MemoryAskStore, gating gate: Gate) {
        self.inner = inner
        self.gate = gate
    }

    var waiting: Int { waiters.count }

    func release() {
        open = true
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }

    private func pass(_ read: Gate) async {
        guard read == gate, !open else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func chats() async throws -> [AskChat] { await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] {
        await pass(.turnsInChat)
        return await inner.turns(inChat: chatID)
    }
    func turn(_ id: String) async throws -> AskTurn? {
        await pass(.turn)
        return await inner.turn(id)
    }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn {
        await pass(.addQuestion)
        return try await inner.addQuestion(turn, newChat: newChat)
    }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { try await inner.saveAnswer(answer, forTurn: turnID) }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func toggleStar(_ star: StarredPassage) async throws -> Bool { try await inner.toggleStar(star) }
    func stars() async throws -> [StarredPassage] { await inner.stars() }
}

/// Whether a run's events have ended.
@MainActor
private final class Ended {
    var done = false
}

/// F1: a chat opened again while its answer is still being written never shows that question as unanswered
/// with Retry, and the engine refuses a second run of a question already running.
@Test @MainActor func aChatReopenedWhileAnsweringNeverOffersASecondRun() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("Still writing"), .hang])
    let first = AskChatSession(engine: engine)
    #expect(first.ask("What colour is the kite?"))
    #expect(await waitFor { first.state.turns.first?.text == "Still writing" })
    let running = try #require(first.state.turns.first)

    // The chat is opened again while the answer is written.
    let reopened = AskChatSession(engine: engine, chatID: running.chatID)
    await reopened.load()
    let shown = try #require(reopened.state.turn(running.id))
    #expect(!shown.canRetry, "a question still being answered offers Retry")
    #expect(shown.inlineError == nil, "a question still being answered shows as unanswered")
    // The engine itself refuses a second run of the same question: it ends at once, asking nothing.
    let second = engine.retry(running.id)
    let ended = Ended()
    let collecting = Task { @MainActor in
        let result = await collect(second)
        ended.done = true
        return result
    }
    #expect(await waitFor { ended.done || world.probes.apple.requests.count > 1 })
    #expect(world.probes.apple.requests.count == 1, "a second run of a running question reached the model")
    second.stop()
    #expect(await collecting.value.turn == nil, "a second run of a running question was started")

    first.stop()
    await first.idle()
    #expect(first.state.turns.first?.phase == .stopped)
    // The reopened chat shows the answer once it is stored.
    #expect(await waitFor { reopened.state.turn(running.id)?.phase == .stopped }, "the reopened chat never showed the stored answer")
    reopened.stop()
}

/// F4: Stop right after a question is asked, or while Retry reads the stored question, is kept: the model is
/// never asked, and the turn shows as stopped.
@Test @MainActor func stopRightAfterAskOrRetryStopsBeforeTheModelIsAsked() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    // The run is held while it stores the question, so Stop surely comes before the model could be asked (the
    // run works off the main actor and could otherwise finish before the next line).
    let storing = GatedAskStore(world.store, gating: .addQuestion)
    var held = engine
    held.history = storing
    let session = AskChatSession(engine: held)
    #expect(session.ask("What colour is the kite?"))
    #expect(await waitForAsync { await storing.waiting == 1 })
    session.stop()
    await storing.release()
    await session.idle()
    let asked = try #require(session.state.turns.first)
    #expect(asked.phase == .stopped, "Stop right after asking was lost")
    #expect(world.probes.apple.requests.isEmpty, "Stop right after asking was lost")

    // Retry with a history slow to read the stored question: Stop while it reads is kept.
    let gated = GatedAskStore(world.store, gating: .turn)
    var slow = engine
    slow.history = gated
    let again = AskChatSession(engine: slow, chatID: asked.chatID)
    await again.load()
    #expect(again.state.turn(asked.id)?.canRetry == true)
    again.retry(asked.id)
    again.stop()
    await gated.release()
    await again.idle()
    #expect(again.state.turns.first?.phase == .stopped, "Stop during Retry's read was lost")
    #expect(world.probes.apple.requests.isEmpty, "Stop during Retry's read was lost")
}

/// F5: a question can't be sent before the chat's history is shown, so a stored chat's earlier turns never
/// vanish behind it.
@Test @MainActor func aChatsEarlierTurnsShowEvenWhenAQuestionComesBeforeTheyLoad() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue.", "The canoe is red."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let first = try #require(await collect(engine.ask("What colour is the kite?")).turn)

    let gated = GatedAskStore(world.store, gating: .turnsInChat)
    var slow = engine
    slow.history = gated
    let session = AskChatSession(engine: slow, chatID: first.chatID)
    let loading = Task { await session.load() }
    let accepted = session.ask("And the canoe?")
    await gated.release()
    await loading.value
    await session.idle()
    #expect(session.state.turns.first?.question == "What colour is the kite?", "the chat's earlier turns vanished")
    if accepted {
        #expect(session.state.turns.map(\.question) == ["What colour is the kite?", "And the canoe?"])
    } else {
        #expect(session.state.turns.map(\.question) == ["What colour is the kite?"])
        #expect(session.ask("And the canoe?"))
        await session.idle()
        #expect(session.state.turns.map(\.question) == ["What colour is the kite?", "And the canoe?"])
    }
}

/// F1: the app keeps one live session per chat, so a chat opened again while its answer is written shows that
/// run, streaming, with Stop; a deleted chat's run is stopped.
@Test @MainActor func aChatOpenedAgainAttachesToItsRunningAnswer() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let sessions = AskChatSessions(engine: try world.engine(apple: [.text("Still writing"), .hang]))
    let first = sessions.session(chatID: nil)
    #expect(first.ask("What colour is the kite?"))
    #expect(await waitFor { first.state.turns.first?.text == "Still writing" })
    let chatID = try #require(first.state.turns.first?.chatID)

    let reopened = sessions.session(chatID: chatID)
    #expect(reopened === first)
    await reopened.load()
    #expect(reopened.state.turns.count == 1)
    #expect(reopened.state.turns[0].phase == .writing && reopened.state.turns[0].canStop)
    #expect(reopened.state.turns[0].text == "Still writing")
    // A new chat always gets its own session.
    #expect(sessions.session(chatID: nil) !== first)

    reopened.stop()
    await reopened.idle()
    #expect(reopened.state.turns[0].phase == .stopped)
    #expect(world.probes.apple.requests.count == 1)

    sessions.forget(chatID)
    #expect(sessions.session(chatID: chatID) !== first)
}

/// F1: a run's question is released once its answer is stored, so it can be retried again then.
@Test func theEngineReleasesAQuestionOnceItsAnswerIsStored() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let turn = try #require(await collect(engine.ask("What colour is the kite?")).turn)
    #expect(engine.running.snapshot.isEmpty)
    await engine.running.finished(turn.id)
    let again = await collect(engine.retry(turn.id))
    #expect(again.turn?.answer?.state == .complete)
    #expect(world.probes.apple.requests.count == 2)
    #expect(engine.running.snapshot.isEmpty)
}

/// F2 and F3: a late result from a superseded dictation is ignored, a start still waiting on a permission
/// prompt is dropped by a cancel, and nothing from a dictation arrives after its end.
@Test func dictationCallbacksBelongToTheirOwnDictation() {
    var state = AskDictationState()
    // A start waiting on a permission prompt, then the field closes: the start never opens the mic.
    let waiting = state.beginStart()
    state.cancel()
    #expect(!state.isCurrent(waiting))
    let opened1 = state.started(waiting)
    #expect(!opened1)
    #expect(!state.listening && !state.starting)
    let delivery1 = state.received(waiting, text: "late", isFinal: false, failed: false)
    #expect(delivery1 == .ignore)

    // A dictation, stopped; a new one begins before the first one's final words arrive.
    let first = state.beginStart()
    let opened2 = state.started(first)
    #expect(opened2 && state.listening)
    let delivery2 = state.received(first, text: "Hello", isFinal: false, failed: false)
    #expect(delivery2 == .text("Hello"))
    state.finish()
    let second = state.beginStart()
    let opened3 = state.started(second)
    #expect(opened3)
    let delivery3 = state.received(first, text: "Hello there", isFinal: true, failed: false)
    #expect(delivery3 == .ignore)
    let delivery4 = state.received(first, text: nil, isFinal: false, failed: true)
    #expect(delivery4 == .ignore)
    #expect(state.listening, "a superseded dictation's end stopped the new one")
    let delivery5 = state.received(second, text: "What", isFinal: false, failed: false)
    #expect(delivery5 == .text("What"))
    let delivery6 = state.received(second, text: "", isFinal: false, failed: false)
    #expect(delivery6 == .ignore)

    // The current dictation fails while listening: its words are kept and the reason is said; then nothing more.
    let delivery7 = state.received(second, text: "What now", isFinal: false, failed: true)
    #expect(delivery7 == .end(text: "What now", problem: AskChatWording.dictationStopped))
    #expect(!state.listening)
    let delivery8 = state.received(second, text: "What now?", isFinal: true, failed: false)
    #expect(delivery8 == .ignore)

    // Stopped by the owner, its final words arrive, with no problem.
    let third = state.beginStart()
    let opened4 = state.started(third)
    #expect(opened4)
    state.finish()
    let delivery9 = state.received(third, text: "Done", isFinal: true, failed: false)
    #expect(delivery9 == .end(text: "Done", problem: nil))
}

/// F6: Starred rows show text only while the privacy revision they were read under is current; otherwise their
/// time only, until a read under the current revision succeeds. A superseded read is dropped.
@Test func starredRowsShowTextOnlyUnderTheRevisionTheyWereReadUnder() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let stars = AskStars(history: world.store, index: world.index, marks: world.marks, now: { askNoon("2026-11-30") })
    try await stars.star(try #require(try await world.index.passages(ofRecording: askID(10), ordinals: 0...0).passages.first))
    let read = try await stars.list().map(AskStarRow.init)

    var list = AskStarredList()
    #expect(list.shown(revision: 1) == nil)
    let token = list.beginRead()
    let kept1 = list.loaded(read, token: token, revision: 1)
    #expect(kept1)
    #expect(list.shown(revision: 1)?.first?.text == "The kite is blue.")
    // A Private mark is asked for: revision 2. The rows read under 1 show their time only…
    let hidden = try #require(list.shown(revision: 2)?.first)
    #expect(hidden.text == nil && hidden.date == read[0].date && hidden.link == read[0].link)
    // …and stay so while a re-read fails (nothing loaded), until a read under 2 succeeds.
    let failed = list.beginRead()
    _ = failed
    #expect(list.shown(revision: 2)?.first?.text == nil)
    // Two reads in flight: the earlier one finishing last is dropped.
    let older = list.beginRead()
    let newer = list.beginRead()
    // Only the latest read may say the list couldn't be read (Gemini K2).
    #expect(list.isCurrent(newer) && !list.isCurrent(older))
    let kept2 = list.loaded(read, token: newer, revision: 2)
    #expect(kept2)
    let kept3 = list.loaded([], token: older, revision: 1)
    #expect(!kept3)
    #expect(list.shown(revision: 2)?.first?.text == "The kite is blue.")
    #expect(list.readRevision == 2)
    list.removing(read[0].link)
    #expect(list.shown(revision: 2) == [])

    // Gemini K1 (review round 2): a star that changed since it was starred, whose recording is then marked
    // Private, shows its time only, with no "Changed since you starred it", as a Private star does.
    let changedStar = StarredPassage(recordingID: askID(30), offset: 0, endOffset: 9, ordinal: 0, passageHash: "old",
                                     date: askNoon("2026-11-29"), created: askNoon("2026-11-30"))
    let changedRow = AskStarRow(StarListing(star: changedStar, content: .changed))
    #expect(changedRow.note == AskChatWording.starChanged)
    var changed = AskStarredList()
    let changedRead = changed.beginRead()
    let changedKept = changed.loaded([changedRow], token: changedRead, revision: 3)
    #expect(changedKept)
    #expect(changed.shown(revision: 3)?.first?.note == AskChatWording.starChanged)
    let underPrivate = try #require(changed.shown(revision: 4)?.first)
    #expect(underPrivate.note == nil, "a changed star kept its note after its recording was marked Private")
    #expect(underPrivate == AskStarRow(StarListing(star: changedStar, content: .privateTimeOnly)))
}

/// F7: a star button acts on what is stored, so an icon drawn before the passage was starred or unstarred
/// elsewhere can't do the opposite of what the owner sees.
@Test func aStarTapActsOnTheStoredStar() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro.", "Then the canoe is red."])
    let engine = try world.engine(apple: [.text(#"Red [1 "canoe is red"]."#), .finish])
    let citation = try #require(await collect(engine.ask("What colour is the canoe?")).turn?.answer?.citations.first)
    let stars = AskStars(history: world.store, index: world.index, marks: world.marks, now: { askNoon("2026-11-30") })
    let passage = try #require(try await world.index.passages(ofRecording: askID(10), ordinals: 1...1).passages.first)
    #expect(citation.link == PassageLink(recordingID: askID(10), offset: passage.startOffset))

    // Starred in the recording view; the chat's tap then unstars it, as its icon (reloaded) shows.
    #expect(try await stars.toggle(passage))
    #expect(try await stars.toggle(citation) == false)
    #expect(try await stars.isStarred(recordingID: askID(10), offset: passage.startOffset) == false)
    #expect(try await stars.toggle(citation))
    #expect(try await stars.isStarred(recordingID: askID(10), offset: passage.startOffset))
    #expect(try await stars.list().count == 1)
}

/// Gemini G3: every session's run reports its question asked and its end, shown or not, so the chats list and
/// Today's recent chats read again.
@Test @MainActor func aRunReportsItsStartAndEndWhetherShownOrNot() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let sessions = AskChatSessions(engine: try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish]))
    var activity = 0
    sessions.onActivity = { activity += 1 }
    let session = sessions.session(chatID: nil)
    #expect(session.ask("What colour is the kite?"))
    await session.idle()
    #expect(activity == 2)
    #expect(await world.store.chats().count == 1)
}

/// Gemini G7: when a question finds no model after all, the chip stops naming one.
@Test func aNoModelAnswerUpdatesTheChip() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The lantern budget is ninety coins."])
    let ready = try world.engine(apple: [.text("unused"), .finish])
    // The chip as read when the chat opened: the model is there.
    var state = AskChatState()
    state.model = await ready.destination()
    #expect(state.chip == "On device · Apple on-device model")
    // Apple Intelligence is turned off before the question.
    let gone = try world.engine(apple: [.text("unused"), .finish], unavailable: "Apple Intelligence is off")
    state.began(placeholder: "pending-1", question: "What is the lantern budget?", scope: AskScope())
    for event in await collect(gone.ask("What is the lantern budget?")).events { state.apply(event) }
    state.ended()
    #expect(state.turns.first?.noModelReason == "Apple Intelligence is off")
    #expect(state.model == .unavailable("Apple Intelligence is off"))
    #expect(state.chip == "On device · No model here")
}

// MARK: Review round 2 of PR #60

/// A history whose answer writes fail as a full disk does, and whose single-turn reads wait until released: a
/// run that couldn't save its answer is held while it files the question it stored.
actor FilingAskStore: AskHistoryStore {
    let inner: MemoryAskStore
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: MemoryAskStore) { self.inner = inner }

    var waiting: Int { waiters.count }

    func release() {
        open = true
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }

    /// Single-turn reads wait again until the next `release()`.
    func hold() { open = false }

    /// Chat reads so far.
    private(set) var chatReads = 0
    private var holdsNextChatRead = false
    private var chatWaiter: CheckedContinuation<Void, Never>?
    /// The next chat read (only that one) waits until `releaseChatRead()`.
    func holdNextChatRead() { holdsNextChatRead = true }
    var chatReadWaiting: Bool { chatWaiter != nil }
    func releaseChatRead() {
        chatWaiter?.resume()
        chatWaiter = nil
    }

    func chats() async throws -> [AskChat] { await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] {
        chatReads += 1
        if holdsNextChatRead {
            holdsNextChatRead = false
            await withCheckedContinuation { chatWaiter = $0 }
        }
        return await inner.turns(inChat: chatID)
    }
    func turn(_ id: String) async throws -> AskTurn? {
        if !open { await withCheckedContinuation { waiters.append($0) } }
        return await inner.turn(id)
    }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn { try await inner.addQuestion(turn, newChat: newChat) }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { throw MemoryAskStore.Full() }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func toggleStar(_ star: StarredPassage) async throws -> Bool { try await inner.toggleStar(star) }
    func stars() async throws -> [StarredPassage] { await inner.stars() }
}

/// H2: a run whose answer couldn't be saved is still filing its question when its turn shows as answered. A
/// follow-up can't be asked in that window, so the run's cleanup never touches it; once filed, the follow-up is
/// asked in the same chat and its Stop works.
@Test @MainActor func aFollowUpAskedWhileAnAnswerIsFiledIsNeverClobbered() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue.", "The canoe is red."])
    let filing = FilingAskStore(world.store)
    var engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    engine.history = filing
    let session = AskChatSession(engine: engine)
    #expect(session.ask("What colour is the kite?"))
    var held = false
    for _ in 0..<300 where !held {
        held = await filing.waiting == 1
        if !held { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
    #expect(held, "the run never filed its question")
    let shown = try #require(session.state.turns.first)
    #expect(shown.notSaved != nil && !shown.isRunning)

    let early = session.ask("And the canoe?")
    #expect(!early, "a follow-up was taken while the last answer was still being filed")
    await filing.release()
    await session.idle()
    #expect(session.state.turns.map(\.question).first == "What colour is the kite?")
    let chatID = try #require(session.storedChatID, "the stored question's chat was lost")
    #expect(shown.chatID == chatID)

    // The follow-up is held while it reads the chat, so Stop surely comes before the model could be asked.
    await filing.holdNextChatRead()
    if !early { #expect(session.ask("And the canoe?")) }
    #expect(await waitForAsync { await filing.chatReadWaiting })
    session.stop()
    await filing.releaseChatRead()
    await session.idle()
    #expect(session.state.turns.map(\.question) == ["What colour is the kite?", "And the canoe?"])
    let followUp = try #require(session.state.turns.last)
    #expect(followUp.phase == .stopped, "Stop on the follow-up was lost")
    #expect(followUp.chatID == chatID, "the follow-up started a chat of its own")
    #expect(world.probes.apple.requests.count == 1)
    #expect(await world.store.turns(inChat: chatID).map(\.question) == ["What colour is the kite?", "And the canoe?"])

    // Review round 2 of PR #60, Z2: the chat read again while a later answer in it is still being filed (a
    // screen opened on it meanwhile) keeps what the session shows, the answer as written and said not to be
    // saved, rather than the stored question with no answer. `load()` checks for an open run before reading
    // the history, and again after.
    func waitUntilFiling() async -> Bool {
        for _ in 0..<300 {
            if await filing.waiting == 1 { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    // The run is open before `load()` starts: the history isn't even read.
    await filing.hold()
    #expect(session.ask("And the kite again?"))
    #expect(await waitUntilFiling(), "the run never filed its question")
    let filed = try #require(session.state.turns.last)
    #expect(filed.question == "And the kite again?" && !filed.isRunning)
    #expect(filed.notSaved != nil && filed.text == "Blue [1].")
    #expect(!session.state.isRunning && session.state.runOpen)
    let readsBefore = await filing.chatReads
    await session.load()
    #expect(await filing.chatReads == readsBefore, "the chat was read while an answer in it was being filed")
    #expect(session.state.turns.last == filed, "reading the chat again replaced the answer being filed")
    #expect(session.state.turns.count == 3)
    await filing.release()
    await session.idle()
    #expect(session.state.turns.last?.notSaved != nil && session.state.turns.last?.text == "Blue [1].")

    // The run opens while `load()` reads the history: what it read is dropped.
    await filing.hold()
    await filing.holdNextChatRead()
    let reading = Task { await session.load() }
    var paused = false
    for _ in 0..<300 where !paused {
        paused = await filing.chatReadWaiting
        if !paused { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
    #expect(paused, "load() never read the chat")
    #expect(session.ask("And the canoe again?"))
    #expect(await waitUntilFiling(), "the run never filed its question")
    let filedAgain = try #require(session.state.turns.last)
    #expect(filedAgain.question == "And the canoe again?" && filedAgain.notSaved != nil && !filedAgain.text.isEmpty)
    #expect(!session.state.isRunning && session.state.runOpen)
    await filing.releaseChatRead()
    await reading.value
    #expect(session.state.turns.last == filedAgain, "a chat read begun before the question replaced its answer")
    #expect(session.state.turns.count == 4)
    await filing.release()
    await session.idle()
    #expect(world.probes.apple.requests.count == 3)
}

/// A history whose first two star reads wait for each other, so two star taps both read before either writes.
actor StarRaceStore: AskHistoryStore {
    let inner = MemoryAskStore()
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func chats() async throws -> [AskChat] { await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] { await inner.turns(inChat: chatID) }
    func turn(_ id: String) async throws -> AskTurn? { await inner.turn(id) }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn { try await inner.addQuestion(turn, newChat: newChat) }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { try await inner.saveAnswer(answer, forTurn: turnID) }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func toggleStar(_ star: StarredPassage) async throws -> Bool { try await inner.toggleStar(star) }
    func stars() async throws -> [StarredPassage] {
        let read = await inner.stars()
        arrived += 1
        if arrived == 2 {
            for continuation in waiting { continuation.resume() }
            waiting = []
        } else if arrived < 2 {
            await withCheckedContinuation { waiting.append($0) }
        }
        return read
    }
}

/// H3: two quick taps on one star leave it as it was, from a citation or from the recording view: a tap reads
/// and flips the star in one step, so two taps can't both read "not starred" and both star.
@Test func twoQuickStarTapsOnOnePassageCancelOut() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro.", "Then the canoe is red."])
    let engine = try world.engine(apple: [.text(#"Red [1 "canoe is red"]."#), .finish])
    let citation = try #require(await collect(engine.ask("What colour is the canoe?")).turn?.answer?.citations.first)
    let passage = try #require(try await world.index.passages(ofRecording: askID(10), ordinals: 1...1).passages.first)
    for startsStarred in [false, true] {
        for fromCitation in [false, true] {
            let race = StarRaceStore()
            if startsStarred {
                try await AskStars(history: race.inner, index: world.index, marks: world.marks).star(passage)
            }
            let stars = AskStars(history: race, index: world.index, marks: world.marks, now: { askNoon("2026-11-30") })
            @Sendable func tap() async throws -> Bool {
                if fromCitation { return try await stars.toggle(citation) }
                return try await stars.toggle(passage)
            }
            async let one = tap()
            async let two = tap()
            let taps = try await [one, two]
            let starred = await race.inner.stars().contains { $0.recordingID == askID(10) && $0.offset == passage.startOffset }
            #expect(starred == startsStarred, "two taps from \(fromCitation ? "a citation" : "the recording view") on a star \(startsStarred ? "on" : "off") left it \(starred ? "on" : "off")")
            #expect(Set(taps) == [true, false])
        }
    }
}

/// T1: deleting a chat while its answer is written stops that run: the answer stops where it was, and the model
/// is asked nothing more.
@Test @MainActor func forgettingAChatStopsItsRunningAnswer() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("Still writing"), .hang])
    let sessions = AskChatSessions(engine: engine)
    let session = sessions.session(chatID: nil)
    #expect(session.ask("What colour is the kite?"))
    #expect(await waitFor { session.state.turns.first?.text == "Still writing" })
    let chatID = try #require(session.state.turns.first?.chatID)

    sessions.forget(chatID)
    #expect(await waitFor { session.state.turns.first?.phase == .stopped }, "a deleted chat's answer kept running")
    session.stop()
    await session.idle()
    #expect(session.state.turns.first?.text == "Still writing")
    #expect(world.probes.apple.requests.count == 1)
    #expect(engine.running.snapshot.isEmpty)
}

/// H1: the permission alerts of the first mic tap make the scene inactive; that never cancels the start waiting
/// on them, so the first tap dictates once the owner allows it. An open mic still stops when the app is
/// interrupted, and going to the background or locking always stops dictation.
@Test func aPermissionAlertNeverCancelsTheFirstDictation() {
    var state = AskDictationState()
    #expect(!state.shouldCancel(for: .inactive) && !state.shouldCancel(for: .active))
    #expect(state.shouldCancel(for: .background))

    // The first tap: the speech and microphone alerts come up while the start waits on them.
    let token = state.beginStart()
    #expect(!state.shouldCancel(for: .inactive), "a permission alert cancelled the first dictation")
    #expect(!state.shouldCancel(for: .active))
    let opened = state.started(token)
    #expect(opened, "the first tap never started dictating")

    // Listening: an interruption, a lock or the background stops the mic.
    #expect(state.shouldCancel(for: .inactive))
    #expect(state.shouldCancel(for: .background))
    #expect(!state.shouldCancel(for: .active))

    // A start sent to the background while an alert is up is cancelled, and never opens the mic.
    let second = state.beginStart()
    #expect(state.shouldCancel(for: .background))
    state.cancel()
    let reopened = state.started(second)
    #expect(!reopened)
}

/// H2: the chat takes no question from the moment one is sent until its run has ended and filed what it stored,
/// even once the turn shows as answered.
@Test func aChatTakesNoQuestionUntilTheLastRunHasClosed() {
    var state = AskChatState()
    #expect(state.acceptsQuestions)
    state.began(placeholder: "pending-1", question: "What colour is the kite?", scope: AskScope())
    #expect(!state.acceptsQuestions && state.runOpen)
    let turn = AskTurn(id: "id-2", chatID: "id-1", position: 0, question: "What colour is the kite?", scope: AskScope(),
                       asked: askNoon("2026-11-30"))
    state.apply(.asked(turn))
    state.apply(.notSaved(turn, "Not saved"))
    #expect(!state.isRunning, "the turn shows as answered")
    #expect(!state.acceptsQuestions, "a question was taken before the run closed")
    #expect(!state.showsStarters)
    state.ended()
    #expect(state.acceptsQuestions && !state.runOpen)
    #expect(state.turns.map(\.id) == ["id-2"])
}

/// A history whose next single-turn read throws, as an I/O error or a store that can't open does.
actor FlakyTurnStore: AskHistoryStore {
    let inner: MemoryAskStore
    private var failsNextTurnRead = false

    init(_ inner: MemoryAskStore) { self.inner = inner }

    func failNextTurnRead() { failsNextTurnRead = true }

    func chats() async throws -> [AskChat] { await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] { await inner.turns(inChat: chatID) }
    func turn(_ id: String) async throws -> AskTurn? {
        if failsNextTurnRead {
            failsNextTurnRead = false
            throw MemoryAskStore.Full()
        }
        return await inner.turn(id)
    }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn { try await inner.addQuestion(turn, newChat: newChat) }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { try await inner.saveAnswer(answer, forTurn: turnID) }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func toggleStar(_ star: StarredPassage) async throws -> Bool { try await inner.toggleStar(star) }
    func stars() async throws -> [StarredPassage] { await inner.stars() }
}

/// Z3 (codex review of ce95b76): a Retry whose read of the stored question fails is not taken for "never
/// stored": nothing is asked or stored, the turn stays as it was with an inline error and Retry, and the chat
/// takes questions. A later Retry with a working read retries the same question.
@Test @MainActor func aRetryWhoseHistoryReadFailsAsksNothingAndCanBeRetried() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let flaky = FlakyTurnStore(world.store)
    var engine = try world.engine(apple: [.text("Half an answer"), .fail(.server(status: 500))])
    engine.history = flaky
    let session = AskChatSession(engine: engine)
    #expect(session.ask("What colour is the kite?"))
    await session.idle()
    let failed = try #require(session.state.turns.first)
    #expect(failed.canRetry && failed.text == "Half an answer")
    let chatID = try #require(session.storedChatID)
    #expect(world.probes.apple.requests.count == 1)

    // Retry, and Stop while its read of the stored question is still waiting; the read fails.
    await flaky.failNextTurnRead()
    session.retry(failed.id)
    session.stop()
    await session.idle()
    #expect(await world.store.turns(inChat: chatID).map(\.id) == [failed.id], "a failed read stored the question again")
    #expect(world.probes.apple.requests.count == 1, "a failed read asked the model")
    #expect(session.state.turns.map(\.id) == [failed.id], "the turn was replaced")
    let kept = try #require(session.state.turns.first)
    #expect(kept.question == failed.question && kept.text == "Half an answer")
    #expect(kept.inlineError != nil && kept.inlineError != failed.inlineError, "the failed read wasn't said")
    #expect(kept.canRetry && !kept.isRunning)
    #expect(session.state.acceptsQuestions && !session.state.isRunning)

    // A Stop tapped while that read waited isn't kept for the next run; Retry, with the history readable,
    // retries the same stored question.
    session.retry(failed.id)
    await session.idle()
    #expect(world.probes.apple.requests.count == 2, "the second Retry didn't reach the model")
    #expect(await world.store.turns(inChat: chatID).map(\.id) == [failed.id])
    #expect(session.state.turns.map(\.id) == [failed.id])
    #expect(session.state.turns.first?.text == "Half an answer")
}
