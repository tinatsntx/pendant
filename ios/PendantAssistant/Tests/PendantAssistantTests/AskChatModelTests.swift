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
    #expect(AskNotice.privateLeftOut.text == AskWording.privateLeftOut)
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
