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
}

// MARK: Starters and templates

/// Every starter chip and "Summarize…" template asks through the same engine path as a typed question:
/// stored with its question, search words and default scope, searched, and answered by the model.
@Test @MainActor func everyStarterAndTemplateAsksThroughTheEnginePath() async throws {
    #expect(AskPrompts.starters.count >= 3 && AskPrompts.summaries.count >= 3)
    for prompt in AskPrompts.all {
        let world = AskWorld()
        let words = prompt.searchText.split(separator: " ").map(String.init)
        world.index.add(askID(10), day: world.today, ["Synthetic talk: \(words.joined(separator: " ")) here."])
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
    enum Gate: Sendable { case turn, turnsInChat }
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

    func chats() async throws -> [AskChat] { try await inner.chats() }
    func turns(inChat chatID: String) async throws -> [AskTurn] {
        await pass(.turnsInChat)
        return try await inner.turns(inChat: chatID)
    }
    func turn(_ id: String) async throws -> AskTurn? {
        await pass(.turn)
        return try await inner.turn(id)
    }
    @discardableResult
    func addQuestion(_ turn: AskTurn, newChat: AskChat?) async throws -> AskTurn { try await inner.addQuestion(turn, newChat: newChat) }
    func saveAnswer(_ answer: AskAnswer, forTurn turnID: String) async throws { try await inner.saveAnswer(answer, forTurn: turnID) }
    func deleteChat(_ chatID: String) async throws { try await inner.deleteChat(chatID) }
    func star(_ star: StarredPassage) async throws { try await inner.star(star) }
    func unstar(recordingID: String, offset: TimeInterval) async throws { try await inner.unstar(recordingID: recordingID, offset: offset) }
    func stars() async throws -> [StarredPassage] { try await inner.stars() }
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
    #expect(await waitFor { first.state.turns.first?.phase == .writing })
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
    let session = AskChatSession(engine: engine)
    #expect(session.ask("What colour is the kite?"))
    session.stop()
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
