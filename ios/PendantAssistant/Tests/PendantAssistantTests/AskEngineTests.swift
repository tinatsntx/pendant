import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// Phase 3b-1 exit criteria that can be checked in code (parity plan Phase 3; design §2.3, §4.3). The
// real router runs every request; scripted providers stand in for Apple's model, a cloud API and a Mac,
// and each records what it was sent. Synthetic data only.

// MARK: On device only, with zero outbound requests

/// A 30-day question whose answer cites two days, with a cloud model and a Mac model first on Ask's route
/// and every switch open: only the on-device model is sent anything.
@Test func aThirtyDayQuestionCitesTwoDaysOnDeviceWithNoOutboundRequest() async throws {
    #expect(KeeperFeatures.transcriptExport == false)
    #expect(KeeperFeatures.cloudAsk == false)
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-05", ["Synthetic notes: the lantern budget is ninety coins."])
    world.index.add(askID(20), day: "2026-11-20", ["We raised the lantern budget to one hundred coins."])
    world.index.add(askID(30), day: "2026-10-01", ["An old lantern budget from long ago."])
    world.index.add(askID(40), day: "2026-11-21", ["Nothing about it here at all."])
    let reply = #"It started at ninety [2 "lantern budget is ninety"] and rose to one hundred [1 "raised the lantern budget"]."#
    let engine = try world.engine(apple: [.text(reply), .finish])

    let status = await engine.destination()
    guard case .ready(let chip) = status else { Issue.record("no on-device model: \(status)"); return }
    #expect(chip.locality == .onDevice)
    #expect(chip.place == "On device")
    #expect(chip.chip == "On device · Apple on-device model")

    let (events, turn) = await collect(engine.ask("What happened with the lantern budget?", scope: AskScope(dates: .last30Days)))
    let answer = try #require(turn?.answer)
    #expect(answer.kind == .model)
    #expect(answer.state == .complete)
    #expect(answer.text == "It started at ninety [2] and rose to one hundred [1].")
    #expect(answer.citations.map(\.recordingID) == [askID(10), askID(20)])
    let days = Set(answer.citations.map { ISO8601DateFormatter().string(from: $0.date).prefix(10) })
    #expect(days == ["2026-11-05", "2026-11-20"])
    #expect(answer.isGrounded)
    #expect(!answer.notices.contains(.notGrounded))
    #expect(answer.destination?.locality == .onDevice)
    #expect(events.contains(.answering(chip)))

    // Zero outbound requests: the cloud and the Mac were never sent anything, Apple's model once.
    #expect(world.probes.offPhoneRequests == 0)
    #expect(world.probes.apple.requests.count == 1)
    let request = try #require(world.probes.apple.requests.first)
    #expect(request.feature == .ask)
    #expect(request.background == false)
    #expect(request.sources == .recordings([askID(10), askID(20)]))
    #expect(request.passageCount == 2)
    // The passage from before the 30 days is not sent.
    #expect(!sentText(request).contains("long ago"))
    #expect(OnDeviceAskModel.context.includesPrivateMaterial)
    #expect(OnDeviceAskModel.context.background == false)
}

/// Even a router that would pick the cloud first never does for Ask: every candidate it keeps is on device.
@Test func askRoutingKeepsOnlyOnDeviceCandidates() async throws {
    let probes = AskProbes()
    let router = try askRouter(apple: [.finish], probes: probes)
    let open = await router.decide(RoutingContext(feature: .ask))
    #expect(open.candidates.first?.locality == .cloud, "the fixture must open the cloud for this to mean anything")
    let ask = await router.decide(OnDeviceAskModel.context)
    #expect(ask.candidates.map(\.locality) == [.onDevice])
    #expect(!ask.skipped.isEmpty)
    #expect(ask.skipped.allSatisfy { $0.reason == .privateMaterial || $0.reason == .awayFromPhone })
    #expect(ask.skipped.contains { $0.ref == ModelRef(provider: "cloud", model: "big") && $0.reason == .privateMaterial })
}

/// A model source that reports an off-phone model is stopped before its text is read.
@Test func anAnswerFromOffThePhoneIsStopped() async throws {
    struct Leaky: AskModelSource {
        func status() async -> AskModelStatus {
            .ready(AskDestination(locality: .onDevice, model: ModelRef(provider: "apple", model: "system"), modelName: "x"))
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.answeredBy(ModelRef(provider: "cloud", model: "big"), .cloud))
                continuation.yield(.event(.text("LEAKED")))
                continuation.finish()
            }
        }
    }
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let now = askNoon(world.today)
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: world.marks, now: { now }), model: Leaky(),
                           history: world.store, now: { now })
    let (events, turn) = await collect(engine.ask("What colour is the kite?"))
    let answer = try #require(turn?.answer)
    #expect(!answer.text.contains("LEAKED"))
    #expect(!events.contains(.text("LEAKED")))
    #expect(answer.state == .failed(AskWording.failed(AskModelLeftPhone())))
}

// MARK: Result states

/// The only match is Private: "nothing outside Private recordings", no model call, no Private source listed.
@Test func onlyPrivateMatchesAnswerNothingOutsidePrivateWithoutAModel() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The secret orchard plan is ready."])
    world.marks.set([askID(10)])
    let engine = try world.engine(apple: [.text("should never run"), .finish])
    let (events, turn) = await collect(engine.ask("What about the orchard plan?"))
    let answer = try #require(turn?.answer)
    #expect(answer.kind == .allMatchesPrivate)
    #expect(answer.text == AskWording.allMatchesPrivate)
    #expect(answer.citations.isEmpty && answer.results.isEmpty && answer.sources.isEmpty)
    #expect(answer.destination == nil)
    #expect(world.probes.apple.requests.isEmpty && world.probes.offPhoneRequests == 0)
    #expect(!events.contains { if case .answering = $0 { true } else { false } })
    #expect(!String(describing: events).contains(askID(10)))
    #expect(!String(describing: events).contains("secret orchard"))
}

/// Nothing matches: "nothing found", no model call.
@Test func nothingMatchedAnswersNothingFoundWithoutAModel() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("no"), .finish])
    let turn = await collect(engine.ask("Where is the canoe?")).turn
    #expect(turn?.answer?.kind == .nothingFound)
    #expect(turn?.answer?.text == AskWording.nothingFound)
    #expect(world.probes.apple.requests.isEmpty)
}

/// An index still being built may still answer, and says the search isn't complete.
@Test func anIncompleteIndexStillAnswersAndSaysSo() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.complete = false
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
    #expect(answer.kind == .model)
    #expect(answer.notices.contains(.searchIncomplete))
    #expect(answer.isGrounded)

    world.index.complete = true
    let found = try #require(await collect(engine.ask("Where is the canoe?")).turn?.answer)
    #expect(!found.notices.contains(.searchIncomplete))
}

@Test func askRefreshesStalePrivacyBeforeEachRetrievalAndStillHonorsPrivateMarks() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.add(askID(11), day: "2026-11-29", ["Another kite is red."])
    var engine = try world.engine(apple: [.finish], unavailable: "Unavailable")
    let marks = world.marks
    engine.refreshPrivacyIndex = {
        marks.set([askID(11)])
        marks.setUnavailable(nil)
    }
    for reason in ["Cold launch", "New sync"] {
        marks.set([askID(10), askID(11)])
        marks.setUnavailable(reason)
        let answer = try #require(await collect(engine.ask("Which kite?")).turn?.answer)
        #expect(answer.results.map(\.text) == ["The kite is blue."])
    }
}

/// Marks that can't be judged now say why.
@Test func marksThatCantBeCheckedSayWhy() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.add(askID(11), day: "2026-11-29", ["Another kite is red."])
    world.marks.set([askID(11)])
    world.marks.setUnavailable("Keeper is still checking new recordings. Try again in a moment.")
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let answer = try #require(await collect(engine.ask("Which kite?")).turn?.answer)
    #expect(answer.notices.contains(.marksUnavailable("Keeper is still checking new recordings. Try again in a moment.")))
    #expect(AskNotice.marksUnavailable("x").text.hasSuffix("x"))
}

/// No model (Apple's needs iOS 26 and Apple Intelligence): Ask says why and offers the matching passages;
/// no other route is tried.
@Test func noModelExplainsWhyAndOffersTheMatchingPassages() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro words.", "The lantern budget is ninety coins."])
    let engine = try world.engine(apple: [.text("unused"), .finish], unavailable: "Needs iOS 26 or later")
    #expect(await engine.destination() == .unavailable("Needs iOS 26 or later"))
    let (events, turn) = await collect(engine.ask("What is the lantern budget?"))
    let answer = try #require(turn?.answer)
    #expect(answer.kind == .noModel("Needs iOS 26 or later"))
    #expect(answer.text == AskWording.noModel("Needs iOS 26 or later"))
    #expect(answer.text.contains("Needs iOS 26 or later"))
    #expect(answer.results.map(\.text) == ["The lantern budget is ninety coins."])
    #expect(answer.results.first?.link == PassageLink(recordingID: askID(10), offset: 10))
    #expect(world.probes.apple.requests.isEmpty && world.probes.offPhoneRequests == 0)
    #expect(!events.contains { if case .answering = $0 { true } else { false } })
}

/// Words the passage index has no passage for (carried over from an older index) are found by phrase
/// search, through the shared source check; a Private hit is left out.
@Test func phraseSearchFindsIndexOnlyWordsAndLeavesPrivateOut() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = FixedPhrases(hits: [PhraseHit(recordingID: askID(30), offset: 0, snippet: "Ghostly orchard synthetic words."),
                                      PhraseHit(recordingID: askID(31), offset: 5, snippet: "Ghostly orchard Private words.")])
    world.marks.set([askID(31)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("Where is the ghostly orchard?")).turn?.answer)
    #expect(answer.kind == .nothingFound)
    #expect(answer.results == [AskSearchResult(recordingID: askID(30), offset: 0, date: nil, text: "Ghostly orchard synthetic words.")])
    #expect(answer.text == AskWording.nothingFound + " " + AskWording.phraseResults)
    // Phrase search has no scopes, so a scoped question doesn't use it.
    let scoped = try #require(await collect(engine.ask("Where is the ghostly orchard?", scope: AskScope(dates: .today))).turn?.answer)
    #expect(scoped.results.isEmpty)
}

// MARK: Citations

@Test func citationsKeepOnlyNumbersSentWithQuotesFromTheirPassage() throws {
    let passage = { (number: Int, text: String) -> RetrievedPassage in
        RetrievedPassage(IndexedPassage(recordingID: askID(UInt32(number)), ordinal: number, startOffset: Double(number) * 10,
                                        endOffset: Double(number) * 10 + 9, day: "2026-11-29", date: askNoon("2026-11-29"),
                                        text: text, hash: "h\(number)", sourceRevision: nil, version: "v1"), isMatch: true)
    }
    let passages = [1: passage(1, "Crème brûlée, at the Harbor Café!"), 2: passage(2, "The kite is blue.")]
    let answer = #"Dessert [1 "creme brulee at the harbor"] and a kite [2 “The KITE is blue”], a cat [9 "cat"], "#
        + #"a guess [2 "the kite is red"], bare [1], and [3 "kite"]."#
    let checked = AskCitations.check(answer, passages: passages)
    #expect(checked.citations.map(\.number) == [1, 2])
    #expect(checked.citations.map(\.quote) == ["creme brulee at the harbor", "The KITE is blue"])
    #expect(checked.dropped == 4)
    #expect(checked.text == "Dessert [1] and a kite [2], a cat, a guess, bare, and.")
    // Destination: each citation opens its passage's audio at the passage's start.
    #expect(checked.citations[0].link == PassageLink(recordingID: askID(1), offset: 10))
    #expect(checked.citations[1].link == PassageLink(recordingID: askID(2), offset: 20))
    // Words must be whole and in order.
    #expect(!AskCitations.contains("The kite is blue.", quote: "ite is"))
    #expect(!AskCitations.contains("The kite is blue.", quote: "blue kite"))
    #expect(!AskCitations.contains("The kite is blue.", quote: "  ... "))
    #expect(AskCitations.markers(in: "[12 \"x\"] [ab] [1 \"unclosed] [4: \"y\"]").map(\.number) == [12, 4])
}

/// An answer with no valid citation is flagged "Not grounded in your recordings".
@Test func anAnswerWithNoValidCitationIsFlagged() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"It is green [1 "kite is green"] and [7 "blue"]."#), .finish])
    let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
    #expect(answer.citations.isEmpty)
    #expect(!answer.isGrounded)
    #expect(answer.notices.contains(.notGrounded))
    #expect(AskNotice.notGrounded.text == "Not grounded in your recordings")
    #expect(answer.text == "It is green and.")
}

/// A citation's destination is its passage's own audio offset, not the recording's start.
@Test func aCitationOpensItsPassageAtItsOffset() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro.", "Middle.", "Then the canoe is red.", "Outro."])
    let engine = try world.engine(apple: [.text(#"Red [1 "canoe is red"]."#), .finish])
    let answer = try #require(await collect(engine.ask("What colour is the canoe?")).turn?.answer)
    let citation = try #require(answer.citations.first)
    #expect(citation.link == PassageLink(recordingID: askID(10), offset: 20))
    #expect(citation.ordinal == 2 && citation.endOffset == 29)
    #expect(citation.passageHash == "\(askID(10))#2#Then the canoe is red.")
    #expect(citation.recordingRevision == "10:10:1" && citation.sourceVersion == "v1")
}

// MARK: Streaming, Stop, Retry, inline errors

/// Text streams as it arrives; Stop cancels the provider's stream and stores what was shown, marked stopped.
/// Retry sends the same question and scope again and replaces the answer.
@Test func stopKeepsWhatWasShownAndRetrySendsTheSameQuestion() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-27", ["The lantern budget is ninety coins."])
    let hanging = try world.engine(apple: [.text(#"So far: ninety [1 "lantern budget is ninety"]"#), .hang])
    let run = hanging.ask("What is the lantern budget?", scope: AskScope(dates: .last7Days))
    var texts: [String] = []
    var last: AskEvent?
    for await event in run.events {
        if case .text(let text) = event {
            texts.append(text)
            run.stop()
        }
        last = event
    }
    let turn = try #require(await run.finished())
    let stopped = try #require(turn.answer)
    #expect(texts == [#"So far: ninety [1 "lantern budget is ninety"]"#])
    #expect(stopped.state == .stopped)
    #expect(stopped.text == "So far: ninety [1]")
    #expect(stopped.citations.count == 1)
    #expect(last == .answered(turn))
    #expect(await eventually { world.probes.apple.cancellations >= 1 }, "the provider's stream was not cancelled")
    #expect(await world.store.turn(turn.id)?.answer?.state == .stopped)

    // Retry: the same question and scope, sent again; the stored answer is replaced.
    let probes = world.probes
    let first = try #require(probes.apple.requests.first)
    let complete = try world.engine(apple: [.text(#"Ninety [1 "lantern budget is ninety"]."#), .finish])
    let retried = try #require(await collect(complete.retry(turn.id)).turn)
    #expect(retried.id == turn.id && retried.scope == AskScope(dates: .last7Days))
    #expect(probes.apple.requests.count == 2)
    #expect(probes.apple.requests[1].messages == first.messages)
    let stored = try #require(await world.store.turn(turn.id)?.answer)
    #expect(stored.state == .complete && stored.text == "Ninety [1].")
    #expect(await world.store.turns(inChat: turn.chatID).count == 1)
}

/// Stop before any text: nothing is sent to the model once Stop is seen, and an empty stopped answer is kept.
@Test func stopBeforeTheModelStartsSendsNothing() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text("x"), .finish])
    let control = AskControl()
    control.stop()
    let turn = AskTurn(id: "t", chatID: "c", position: 0, question: "What colour is the kite?", scope: AskScope(), asked: Date())
    let answer = await engine.answer(for: turn, earlier: [], control: control, emit: { _ in })
    #expect(answer.state == .stopped && answer.text.isEmpty)
    #expect(world.probes.apple.requests.isEmpty)
}

/// A failure before or during the answer is stored as an inline error on that question.
@Test func aFailureIsAnInlineErrorOnItsQuestion() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let during = try world.engine(apple: [.text("Half an answer"), .fail(.server(status: 500))])
    let midway = try #require(await collect(during.ask("What colour is the kite?")).turn)
    #expect(midway.answer?.state == .failed(AskWording.failed(ModelError.server(status: 500))))
    #expect(midway.answer?.text == "Half an answer")
    #expect(await world.store.turn(midway.id)?.answer?.state == midway.answer?.state)

    let before = try world.engine(apple: [.fail(.unavailable("Apple's model is still downloading"))])
    let early = try #require(await collect(before.ask("What colour is the kite?")).turn)
    #expect(early.answer?.state == .failed(AskWording.failed(ModelError.unavailable("Apple's model is still downloading"))))
    #expect(early.answer?.text == "")
    #expect(world.probes.offPhoneRequests == 0)
}

/// A history that can't be written still answers, and says it wasn't saved.
@Test func anAnswerThatCantBeStoredIsShownAndSaysSo() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    await world.store.setFailsWrites(true)
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let (events, turn) = await collect(engine.ask("What colour is the kite?"))
    #expect(turn?.answer?.text == "Blue [1].")
    guard case .notSaved(_, let reason)? = events.last else { Issue.record("expected notSaved, got \(String(describing: events.last))"); return }
    #expect(reason.hasPrefix("Not saved"))
    #expect(await world.store.chats().isEmpty)
}

// MARK: Follow-ups

/// A follow-up searches with the earlier question's words too, and sends the earlier answer while its
/// sources are allowed. Once one of them is Private, that answer's text never reaches the model again;
/// its question still does.
@Test func aFollowUpLeavesOutAnAnswerWhoseSourceIsNowPrivate() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-28", ["Synthetic lease talk: renew for one year."])
    world.index.add(askID(20), day: "2026-11-29", ["The lease deposit is two months."])
    let first = try world.engine(apple: [.text(#"SECRET-ANSWER renew for one year [1 "renew for one year"]."#), .finish])
    let opening = try #require(await collect(first.ask("What about the lease renewal?")).turn)
    #expect(opening.answer?.sources == [askID(10)] || opening.answer?.sources == [askID(10), askID(20)])

    // While its sources are allowed, the earlier answer is part of the follow-up's context.
    let allowed = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
    _ = await collect(allowed.ask("And the deposit?", chatID: opening.chatID))
    let withHistory = try #require(world.probes.apple.requests.last)
    #expect(sentText(withHistory).contains("SECRET-ANSWER"))
    #expect(sentText(withHistory).contains("What about the lease renewal?"))

    // Now its recording is Private: the next follow-up keeps the question and leaves the answer out.
    world.marks.set([askID(10)])
    let later = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
    let followUp = try #require(await collect(later.ask("And the deposit again?", chatID: opening.chatID)).turn)
    let request = try #require(world.probes.apple.requests.last)
    #expect(!sentText(request).contains("SECRET-ANSWER"))
    #expect(!sentText(request).contains("renew for one year"))
    #expect(sentText(request).contains("What about the lease renewal?"))
    #expect(sentText(request).contains(AskPromptText.answerLeftOut))
    #expect(request.sources == .recordings([askID(20)]))
    #expect(followUp.answer?.sources == [askID(20)])
    #expect(followUp.position == 2)
    // The chat history still holds the old text (plan §1 limit): it is shown, never sent.
    #expect(await world.store.turn(opening.id)?.answer?.text.contains("SECRET-ANSWER") == true)
}

/// An earlier answer whose sources are unknown counts as Private and is left out too.
@Test func anEarlierAnswerWithUnknownSourcesIsLeftOut() async throws {
    let world = AskWorld()
    world.index.add(askID(20), day: "2026-11-29", ["The lease deposit is two months."])
    let chat = AskChat(id: "chat", title: "Lease", created: askNoon("2026-11-29"), updated: askNoon("2026-11-29"))
    let earlier = AskTurn(id: "q1", chatID: "chat", position: 0, question: "Lease?", scope: AskScope(), asked: askNoon("2026-11-29"))
    try await world.store.addQuestion(earlier, newChat: chat)
    try await world.store.saveAnswer(AskAnswer(id: "a1", text: "UNSOURCED-TEXT", kind: .model, state: .complete, sources: [],
                                               answered: askNoon("2026-11-29")), forTurn: "q1")
    let engine = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
    _ = await collect(engine.ask("And the deposit?", chatID: "chat"))
    let request = try #require(world.probes.apple.requests.last)
    #expect(!sentText(request).contains("UNSOURCED-TEXT"))
    #expect(sentText(request).contains("Lease?"))
}

// MARK: Starter prompts and templates

@Test func startersAndTemplatesAreKeepersOwnAndSearchable() async throws {
    let all = AskPrompts.all
    #expect(Set(all.map(\.id)).count == all.count)
    #expect(AskPrompts.starters.count >= 3 && AskPrompts.summaries.count == 5)
    for prompt in all {
        #expect(!QueryTerms.searchWords(prompt.searchText).isEmpty, "\(prompt.id) searches for nothing")
        #expect(!prompt.title.isEmpty && !prompt.question.isEmpty)
    }
    #expect(AskPrompts.prompt(id: "summary-advice")?.scope == AskScope(dates: .last30Days))

    // A template goes through the same retrieval, citations and Private checks as a typed question.
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["My advice: try the early ferry."])
    world.index.add(askID(11), day: "2026-11-29", ["More advice I suggest you keep private."])
    world.marks.set([askID(11)])
    let template = try #require(AskPrompts.prompt(id: "summary-advice"))
    let engine = try world.engine(apple: [.text(#"Take the early ferry [1 "try the early ferry"]."#), .finish])
    let turn = try #require(await collect(engine.ask(template)).turn)
    #expect(turn.question == template.question && turn.searchText == template.searchText && turn.scope == template.scope)
    #expect(turn.answer?.isGrounded == true)
    let request = try #require(world.probes.apple.requests.last)
    #expect(sentText(request).contains(template.question))
    #expect(!sentText(request).contains("keep private"))
    #expect(request.sources == .recordings([askID(10)]))
}

// MARK: Chats

@Test func chatsListDeleteAndTitle() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let turn = try #require(await collect(engine.ask("What colour is the kite?\nSecond line")).turn)
    #expect(try await engine.chats().map(\.title) == ["What colour is the kite?"])
    #expect(try await engine.turns(inChat: turn.chatID).map(\.id) == [turn.id])
    try await engine.deleteChat(turn.chatID)
    #expect(try await engine.chats().isEmpty)
    #expect(await world.store.turn(turn.id) == nil)
    #expect(AskChat.title(for: String(repeating: "a", count: 80)).count == AskChat.titleLength)
    #expect(await engine.ask("   ").finished() == nil)
}

// MARK: Stars

@Test func starsListTextOrTimeOnlyAndPlayFromTheStar() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Intro.", "The kite is blue."])
    world.index.add(askID(20), day: "2026-11-29", ["The canoe is red."])
    world.index.add(askID(30), day: "2026-11-29", ["The boat is green."])
    let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
    let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
    var clock = askNoon("2026-11-30")
    let stars = AskStars(history: world.store, index: world.index, marks: world.marks, now: { [clock] in clock })
    try await stars.star(try #require(answer.citations.first))
    clock = clock.addingTimeInterval(1)
    let canoe = try #require(try await world.index.passages(ofRecording: askID(20), ordinals: 0...0).passages.first)
    try await AskStars(history: world.store, index: world.index, marks: world.marks, now: { [clock] in clock }).star(canoe)
    let boat = try #require(try await world.index.passages(ofRecording: askID(30), ordinals: 0...0).passages.first)
    try await AskStars(history: world.store, index: world.index, marks: world.marks,
                       now: { [clock] in clock.addingTimeInterval(1) }).star(boat)

    var listed = try await stars.list()
    #expect(listed.map(\.content) == [.text("The boat is green."), .text("The canoe is red."), .text("The kite is blue.")])
    #expect(listed.last?.link == PassageLink(recordingID: askID(10), offset: 10))
    #expect(try await stars.isStarred(recordingID: askID(10), offset: 10))

    // Now Private: time only, no text. Re-transcribed: time only, marked changed.
    world.marks.set([askID(20)])
    world.index.replace(askID(30), ordinal: 0, text: "The boat is purple.")
    listed = try await stars.list()
    #expect(listed.map(\.content) == [.changed, .privateTimeOnly, .text("The kite is blue.")])
    #expect(listed[1].star.date == canoe.date)

    try await stars.unstar(recordingID: askID(10), offset: 10)
    #expect(try await stars.list().count == 2)
}

// MARK: Source guard

private let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The Ask engine, its store and its stars never reach a network provider, the transport module, the
/// pasteboard or a share sheet (#32 is off): Ask uses only the on-device model source.
@Test func askSourcesNeverReachTheNetworkOrShare() throws {
    let folders = ["Sources/PendantAssistant", "Sources/PendantAssistantStore"]
    var files: [URL] = []
    for folder in folders {
        let enumerator = try #require(FileManager.default.enumerator(at: packageRoot.appending(path: folder), includingPropertiesForKeys: nil))
        files += enumerator.compactMap { $0 as? URL }.filter {
            $0.pathExtension == "swift" && ($0.lastPathComponent.hasPrefix("Ask") || folder.hasSuffix("Store"))
        }
    }
    #expect(files.count >= 7)
    let forbidden = ["NetworkAdapters", "PendantModelsTransport", "HTTPStream", "NetworkProvider", "UIPasteboard",
                     "NSPasteboard", "UIActivityViewController", "ShareLink", "HandoffComposer", "ShortcutHandlers"]
    for file in files {
        let source = try String(contentsOf: file, encoding: .utf8)
        for name in forbidden {
            #expect(!source.contains(name), "\(file.lastPathComponent) mentions \(name)")
        }
    }
    let engine = try String(contentsOf: packageRoot.appending(path: "Sources/PendantAssistant/AskEngine.swift"), encoding: .utf8)
    #expect(engine.contains("includesPrivateMaterial: true"))
}

// MARK: Codex review of PR #58

/// Private phrase hits never take the places of allowed ones: ten Private hits ahead of an allowed one
/// still leave the allowed one found, and the answer says Private matches were left out.
@Test func privatePhraseHitsNeverCrowdOutAnAllowedOne() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let hidden = (0..<10).map { PhraseHit(recordingID: askID(100), offset: Double($0), snippet: "Ghostly orchard private words \($0).") }
    let phrases = PagedPhrases(hidden + [PhraseHit(recordingID: askID(200), offset: 5, snippet: "Ghostly orchard allowed words.")])
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("ghostly orchard")).turn?.answer)
    #expect(answer.kind == .nothingFound)
    #expect(answer.results == [AskSearchResult(recordingID: askID(200), offset: 5, date: nil, text: "Ghostly orchard allowed words.")])
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(!answer.notices.contains(.searchIncomplete))
    #expect(phrases.limits.contains { $0 > AskEngine.phraseResults }, "phrase search was not read past its first page")
    #expect(!String(describing: answer).contains("private words"))
    #expect(world.probes.apple.requests.isEmpty)
}

/// Every phrase hit read and every one Private: the same claim as retrieval's `allMatchesPrivate`, with no
/// source listed.
@Test func onlyPrivatePhraseHitsAnswerNothingOutsidePrivate() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = PagedPhrases((0..<12).map { PhraseHit(recordingID: askID(100), offset: Double($0), snippet: "Ghostly orchard \($0).") })
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("ghostly orchard")).turn?.answer)
    #expect(answer.kind == .allMatchesPrivate)
    #expect(answer.text == AskWording.allMatchesPrivate)
    #expect(answer.results.isEmpty && answer.sources.isEmpty)
}

/// More Private phrase hits than phrase search reads: Ask doesn't claim every match is Private. It says
/// Private matches were left out and that the search isn't complete.
@Test func aPhraseScanThatStopsEarlyNeverClaimsAllPrivate() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let count = AskEngine.phraseScanLimit + 1
    let phrases = PagedPhrases((0..<count).map { PhraseHit(recordingID: askID(100), offset: Double($0), snippet: "Ghostly orchard \($0).") })
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("ghostly orchard")).turn?.answer)
    #expect(answer.kind == .nothingFound)
    #expect(answer.results.isEmpty)
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(answer.notices.contains(.searchIncomplete))
    #expect(phrases.limits.max() == AskEngine.phraseScanLimit)
}

/// Two follow-ups asked at once in one chat, both reading the chat before either is stored, still get
/// their own positions: the store gives each its position in the same write as the question.
@Test func concurrentFollowUpsGetTheirOwnPositions() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let history = BarrierAskStore(parties: 2)
    let chat = AskChat(id: "chat", title: "Kite", created: askNoon("2026-11-29"), updated: askNoon("2026-11-29"))
    try await history.addQuestion(AskTurn(id: "q0", chatID: "chat", position: 0, question: "Kite?", scope: AskScope(),
                                          asked: askNoon("2026-11-29")), newChat: chat)
    let now = askNoon(world.today)
    let ids = world.ids
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: world.marks, now: { now }),
                           model: OnDeviceAskModel(router: try askRouter(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish],
                                                                         probes: world.probes)),
                           history: history, now: { now }, makeID: { ids.id() })
    async let first = collect(engine.ask("What colour is the kite?", chatID: "chat"))
    async let second = collect(engine.ask("And the kite again?", chatID: "chat"))
    let (a, b) = await (first, second)
    let positions = [a.turn?.position, b.turn?.position].compactMap { $0 }
    #expect(Set(positions) == [1, 2])
    let stored = try await history.turns(inChat: "chat")
    #expect(stored.map(\.position) == [0, 1, 2])
    #expect(Set(stored.map(\.id)).count == 3)
    #expect(stored.allSatisfy { $0.answer != nil || $0.id == "q0" })
}

// MARK: Review round 1 of PR #58 (part A): the "nothing outside Private" claim in the phrase fallback

/// A five-word question whose fifth word is only in an allowed carried-over recording: phrase search must look
/// for it, and Ask never claims every match is Private.
@Test func aFifthWordOnlyInAnAllowedRecordingIsFoundNotClaimedPrivate() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(100), offset: 0, snippet: "Synthetic budget words."),
                                      PhraseHit(recordingID: askID(200), offset: 4, snippet: "Synthetic landlord words.")])
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("budget lease deposit repairs landlord")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.results.map(\.recordingID) == [askID(200)])
    #expect(answer.notices.contains(.privateLeftOut))
}

/// More words than phrase search looks for alone: a word it never searched may be in an allowed recording,
/// so Ask says the search isn't complete instead of claiming every match is Private.
@Test func wordsPhraseSearchSkipsNeverAllowAnAllPrivateClaim() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let words = ["amber", "bramble", "copper", "dapple", "ember", "fennel", "garnet", "hazel", "indigo", "juniper", "kestrel",
                 "lantern", "meadow", "nutmeg", "orchard", "pewter", "quartz", "russet", "saffron", "thistle", "umber",
                 "velvet", "willow", "xylem", "yarrow", "zephyr", "acorn", "birch", "cobalt", "dune", "elm", "fjord", "grove"]
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(100), offset: 0, snippet: "Synthetic amber words.")])
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask(words.joined(separator: " "))).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(answer.notices.contains(.searchIncomplete))
}

/// Marks that can't judge (a day marked, no current archive index) make every phrase hit Private: Ask says
/// the marks can't be checked, never "nothing outside your Private recordings".
@Test func marksThatCantJudgeNeverGiveAnAllPrivateClaimFromPhraseSearch() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(100), offset: 0, snippet: "Ghostly orchard words.")])
    world.marks.set([askID(100)])
    world.marks.setUnavailable("Keeper is still checking new recordings. Try again in a moment.")
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("ghostly orchard")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.text != AskWording.allMatchesPrivate)
    #expect(answer.notices.contains(.marksUnavailable("Keeper is still checking new recordings. Try again in a moment.")))
    #expect(answer.results.isEmpty)
}

/// The passage index's only match is Private, but a carried-over recording (no passages) that is allowed
/// holds another of the question's words: Ask offers it, and never claims every match is Private.
@Test func aPrivatePassageMatchDoesNotHideAnAllowedCarriedOverMatch() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Synthetic amber lantern."])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(10), offset: 0, snippet: "Synthetic amber lantern."),
                                      PhraseHit(recordingID: askID(30), offset: 0, snippet: "Ghostly orchard words.")])
    world.marks.set([askID(10)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("amber orchard")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.results.map(\.recordingID) == [askID(30)])
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(world.probes.apple.requests.isEmpty)
    #expect(!String(describing: answer).contains("amber lantern"))
}

// MARK: Review round 1 of PR #58 (part B)

/// P1 addition: a follow-up's retrieval also searches the earlier questions' words; phrase search must too
/// before Ask may claim every match is Private.
@Test func aFollowUpsEarlierWordsAreSearchedBeforeClaimingAllPrivate() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(100), offset: 0, snippet: "Synthetic budget words."),
                                      PhraseHit(recordingID: askID(200), offset: 4, snippet: "Synthetic landlord words.")])
    world.marks.set([askID(100)])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let opening = try #require(await collect(engine.ask("landlord")).turn)
    #expect(opening.answer?.results.map(\.recordingID) == [askID(200)])
    let followUp = try #require(await collect(engine.ask("budget", chatID: opening.chatID)).turn?.answer)
    #expect(followUp.kind != .allMatchesPrivate)
    #expect(followUp.results.map(\.recordingID) == [askID(200)])
    #expect(followUp.notices.contains(.privateLeftOut))
}

/// P4: a question scoped by date can't be phrase-searched, so while the index holds recordings carried over
/// from an older index (no passages, no days), a Private passage match never becomes "nothing outside
/// Private". With none carried over, the claim stands.
@Test func aScopedQuestionNeverClaimsAllPrivateWhileCarriedOverRecordingsExist() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Synthetic amber lantern."])
    world.marks.set([askID(10)])
    let carried = try world.engine(apple: [.text("unused"), .finish], phrases: ExactPhrases(hits: [], indexOnly: true))
    let answer = try #require(await collect(carried.ask("amber lantern", scope: AskScope(dates: .last7Days))).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(answer.notices.contains(.searchIncomplete))
    #expect(answer.results.isEmpty)
    let none = try world.engine(apple: [.text("unused"), .finish], phrases: ExactPhrases(hits: [], indexOnly: false))
    let claimed = try #require(await collect(none.ask("amber lantern", scope: AskScope(dates: .last7Days))).turn?.answer)
    #expect(claimed.kind == .allMatchesPrivate)
    #expect(world.probes.apple.requests.isEmpty)
}

/// Stops the run the first time the marks are asked after the model's status was read: that is request
/// assembly's own source check, between the last Stop check and the model's stream.
final class StopDuringAssembly: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    let control = AskControl()
    func arm() { lock.withLock { armed = true } }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        if lock.withLock({ armed }) { control.stop() }
        return []
    }
}

struct ArmingModel: AskModelSource {
    let inner: OnDeviceAskModel
    let marks: StopDuringAssembly
    func status() async -> AskModelStatus {
        let status = await inner.status()
        marks.arm()
        return status
    }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> { inner.stream(request) }
}

final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [AskEvent] = []
    func append(_ event: AskEvent) { lock.withLock { all.append(event) } }
    var events: [AskEvent] { lock.withLock { all } }
}

/// B1: Stop while the request is being assembled sends nothing: no "answering", no model call.
@Test func stopDuringAssemblySendsNothingToTheModel() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let marks = StopDuringAssembly()
    let now = askNoon(world.today)
    let model = ArmingModel(inner: OnDeviceAskModel(router: try askRouter(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish],
                                                                          probes: world.probes)),
                            marks: marks)
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }), model: model,
                           history: world.store, now: { now })
    let box = EventBox()
    let turn = AskTurn(id: "t", chatID: "c", position: 0, question: "What colour is the kite?", scope: AskScope(), asked: now)
    let answer = await engine.answer(for: turn, earlier: [], control: marks.control, emit: { box.append($0) })
    #expect(answer.state == .stopped)
    #expect(answer.text.isEmpty)
    #expect(!box.events.contains { if case .answering = $0 { true } else { false } })
    #expect(world.probes.apple.requests.isEmpty)
}

/// B5: two starred passages of one recording that disagree on provenance make that recording untrusted, as
/// retrieval and request assembly do: neither star shows text.
@Test func starsWhosePassagesDisagreeOnProvenanceShowNoText() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue.", "The canoe is red."])
    world.index.setSpan(askID(10), ordinal: 1, DateInterval(start: askNoon("2026-11-29"), duration: 60))
    let stars = AskStars(history: world.store, index: world.index, marks: world.marks, now: { askNoon("2026-11-30") })
    let read = try await world.index.passages(ofRecording: askID(10), ordinals: 0...1).passages
    for passage in read { try await stars.star(passage) }
    let listed = try await stars.list()
    #expect(listed.count == 2)
    #expect(listed.allSatisfy { $0.content == .privateTimeOnly }, "\(listed.map(\.content))")
}

/// B6: a quote of stop words only ("the") grounds nothing.
@Test func aQuoteOfStopWordsOnlyIsNoCitation() async throws {
    let passage = RetrievedPassage(IndexedPassage(recordingID: askID(1), ordinal: 0, startOffset: 0, endOffset: 9, day: "2026-11-29",
                                                  date: askNoon("2026-11-29"), text: "The kite is blue.", hash: "h",
                                                  sourceRevision: nil, version: "v1"), isMatch: true)
    for quote in ["the", "The", "is the", "el"] {
        let checked = AskCitations.check("Yes [1 \"\(quote)\"].", passages: [1: passage])
        #expect(checked.citations.isEmpty, "\(quote) counted as a citation")
    }
    #expect(AskCitations.check(#"Yes [1 "the kite"]."#, passages: [1: passage]).citations.count == 1)
    #expect(AskCitations.check(#"Yes [0 "kite"] [1, 2]."#, passages: [1: passage]).citations.isEmpty)

    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let engine = try world.engine(apple: [.text(#"It is blue [1 "the"]."#), .finish])
    let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
    #expect(answer.notices.contains(.notGrounded))
    #expect(!answer.isGrounded)
}

// MARK: Review round 2 of PR #58

/// C1: a follow-up of stop words only ("What did they say about it?", "Tell me more") carries on the earlier
/// question's one word. Phrase search must still search it, as the opening question's did: an allowed
/// recording carried over from an older index holds it, so Ask offers it and never claims every match is
/// Private.
@Test func aStopWordFollowUpStillPhraseSearchesTheEarlierWord() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Synthetic lease terms."])
    world.marks.set([askID(10)])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(10), offset: 0, snippet: "Synthetic lease terms."),
                                      PhraseHit(recordingID: askID(30), offset: 0, snippet: "Older lease words.")])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let opening = try #require(await collect(engine.ask("What about the lease?")).turn)
    #expect(opening.answer?.results.map(\.recordingID) == [askID(30)])
    for question in ["What did they say about it?", "Tell me more"] {
        let answer = try #require(await collect(engine.ask(question, chatID: opening.chatID)).turn?.answer)
        #expect(answer.kind != .allMatchesPrivate, "\(question)")
        #expect(answer.results.map(\.recordingID) == [askID(30)], "\(question)")
        #expect(answer.notices.contains(.privateLeftOut), "\(question)")
        #expect(!String(describing: answer).contains("Synthetic lease"))
    }
    #expect(world.probes.apple.requests.isEmpty)
}

/// C1 with no Private match: the stop-word follow-up finds the carried-over recording as the opening did.
@Test func aStopWordFollowUpFindsTheCarriedOverRecordingWithNoPrivateMatch() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(30), offset: 0, snippet: "Older lease words.")])
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let opening = try #require(await collect(engine.ask("What about the lease?")).turn)
    #expect(opening.answer?.results.map(\.recordingID) == [askID(30)])
    let answer = try #require(await collect(engine.ask("Tell me more", chatID: opening.chatID)).turn?.answer)
    #expect(answer.results.map(\.recordingID) == [askID(30)])
    #expect(world.probes.apple.requests.isEmpty)
}

/// Phrase search that, when first asked, finds the marks able to judge again: the archive index became
/// current while Ask was searching.
struct SettlingPhrases: PhraseSearching {
    let inner: ExactPhrases
    let marks: SwitchableMarks
    func hasIndexOnlyRecordings() async throws -> Bool { try await inner.hasIndexOnlyRecordings() }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        marks.setUnavailable(nil)
        return try await inner.phrase(text, limit: limit)
    }
}

/// C2: retrieval could not judge (a day marked, the archive index not current), so it counted every match
/// as Private. The marks can judge again by the time phrase search ends, but what retrieval left out was
/// never judged: Ask never claims every match is Private.
@Test func marksThatCouldNotJudgeDuringRetrievalNeverGiveAnAllPrivateClaim() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Synthetic amber lantern."])
    world.marks.set([askID(10)])
    let reason = "Keeper is still checking new recordings. Try again in a moment."
    world.marks.setUnavailable(reason)
    let phrases = SettlingPhrases(inner: ExactPhrases(hits: [PhraseHit(recordingID: askID(10), offset: 0,
                                                                        snippet: "Synthetic amber lantern.")]),
                                  marks: world.marks)
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("amber lantern")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.text != AskWording.allMatchesPrivate)
    #expect(answer.notices.contains(.marksUnavailable(reason)))
    #expect(answer.results.isEmpty)
    #expect(world.probes.apple.requests.isEmpty)
}

/// Marks over page ranges, judged as `StoredPrivacyMarks` judges them: a recording by its transcript as the
/// index holds it now, or by the snapshot read with the text.
final class RangeMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var marks = PrivateMarkSet()
    let index: AskIndex

    init(index: AskIndex) { self.index = index }

    func mark(_ range: RecordingRange) { lock.withLock { marks.mark(range) } }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        StoredPrivacyMarks.privateRecordings(among: ids, marks: lock.withLock { marks }, sources: index.sources(of: ids),
                                             clock: nil)
    }

    func privateRecordings(among ids: Set<String>, snapshots: [String: TranscriptSource]) async -> Set<String> {
        StoredPrivacyMarks.privateRecordings(among: ids, marks: lock.withLock { marks }, sources: snapshots, clock: nil)
    }
}

/// C3: an earlier answer was drawn from recording 10's transcript of pages 10-15. A re-transcription now
/// covers pages 10-12 only, and pages 13-15 are marked Private. Judged by the transcript as it is now,
/// recording 10 is allowed, but the earlier answer came from Private pages: its text never reaches the
/// model.
@Test func anEarlierAnswerIsJudgedByTheTranscriptItCameFrom() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-28", ["The canoe budget is ninety."])
    world.index.setRevision(askID(10), "10:15:6")
    world.index.add(askID(50), day: "2026-11-29", ["The kite is blue."])
    let marks = RangeMarks(index: world.index)
    let now = askNoon(world.today)
    let ids = world.ids
    func engine(_ script: [ScriptStep]) throws -> AskEngine {
        AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }),
                  model: OnDeviceAskModel(router: try askRouter(apple: script, probes: world.probes)),
                  history: world.store, now: { now }, makeID: { ids.id() })
    }
    let first = try engine([.text(#"SECRET-CANOE ninety [1 "canoe budget"]."#), .finish])
    let opening = try #require(await collect(first.ask("What is the canoe budget?")).turn)
    #expect(opening.answer?.kind == .model)
    #expect(sentText(world.probes.apple.requests.last).contains("canoe budget"))

    world.index.setRevision(askID(10), "10:12:3")
    marks.mark(RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: 13, packet: 0),
                              end: PagePosition(page: 15, packet: PagePosition.endOfPage)))
    let later = try engine([.text(#"Blue [1 "kite is blue"]."#), .finish])
    _ = await collect(later.ask("And the kite colour?", chatID: opening.chatID))
    let request = try #require(world.probes.apple.requests.last)
    #expect(world.probes.apple.requests.count == 2)
    #expect(!sentText(request).contains("SECRET-CANOE"))
    #expect(sentText(request).contains(AskPromptText.answerLeftOut))
    #expect(sentText(request).contains("What is the canoe budget?"))
}

/// A model whose status check runs `onStatus` first: something that happens between retrieval and request
/// assembly, as `KeeperAsk` awaits the model's status there.
struct StatusHookModel: AskModelSource {
    let inner: OnDeviceAskModel
    let onStatus: @Sendable () -> Void
    func status() async -> AskModelStatus {
        onStatus()
        return await inner.status()
    }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> { inner.stream(request) }
}

/// M1: a recording marked Private after retrieval but before the request is assembled never reaches the
/// model: assembly's own source check leaves it out.
@Test func aRecordingMarkedPrivateBeforeAssemblyIsNeverSent() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let now = askNoon(world.today)
    let marks = world.marks
    let model = StatusHookModel(inner: OnDeviceAskModel(router: try askRouter(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish],
                                                                             probes: world.probes)),
                                onStatus: { marks.set([askID(10)]) })
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }), model: model,
                           history: world.store, now: { now })
    let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
    #expect(world.probes.apple.requests.isEmpty)
    #expect(!sentText(world.probes.apple.requests.last).contains("kite is blue"))
    #expect(answer.kind == .nothingUsable)
    #expect(!String(describing: answer).contains("kite is blue"))
}

/// M2: with phrase search on, as Keeper runs Ask, a phrase hit on the Private recording is never listed with
/// the "nothing outside your Private recordings" reply.
@Test func onlyPrivateMatchesWithPhraseSearchListNoPrivateHit() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The secret orchard plan is ready."])
    world.marks.set([askID(10)])
    let phrases = ExactPhrases(hits: [PhraseHit(recordingID: askID(10), offset: 0, snippet: "The secret orchard plan is ready.")])
    let engine = try world.engine(apple: [.text("should never run"), .finish], phrases: phrases)
    let (events, turn) = await collect(engine.ask("What about the orchard plan?"))
    let answer = try #require(turn?.answer)
    #expect(answer.kind == .allMatchesPrivate)
    #expect(answer.results.isEmpty && answer.citations.isEmpty && answer.sources.isEmpty)
    #expect(!answer.results.contains { $0.recordingID == askID(10) })
    #expect(!String(describing: events).contains("secret orchard"))
    #expect(world.probes.apple.requests.isEmpty)
}

/// G1 (Gemini, round 2): a question scoped by date can't be phrase-searched. When nothing matches it and the
/// index holds recordings carried over from an older index (or can't tell), they were never searched: the
/// reply says the search isn't complete. With none carried over, it says nothing more.
@Test func aScopedQuestionWithNoMatchSaysTheSearchIsIncompleteWhileCarriedOverRecordingsExist() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let carried = try world.engine(apple: [.text("unused"), .finish], phrases: ExactPhrases(hits: [], indexOnly: true))
    let answer = try #require(await collect(carried.ask("amber lantern", scope: AskScope(dates: .last7Days))).turn?.answer)
    #expect(answer.kind == .nothingFound)
    #expect(answer.notices.contains(.searchIncomplete))
    #expect(answer.results.isEmpty)
    let none = try world.engine(apple: [.text("unused"), .finish], phrases: ExactPhrases(hits: [], indexOnly: false))
    let complete = try #require(await collect(none.ask("amber lantern", scope: AskScope(dates: .last7Days))).turn?.answer)
    #expect(complete.kind == .nothingFound)
    #expect(!complete.notices.contains(.searchIncomplete))
    #expect(world.probes.apple.requests.isEmpty)
}

/// Stops the run, and counts every recording Private, the first time the marks are asked after the model's
/// status was read: assembly then has nothing to send.
final class StopAndHideDuringAssembly: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    let control = AskControl()
    func arm() { lock.withLock { armed = true } }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        guard lock.withLock({ armed }) else { return [] }
        control.stop()
        return ids
    }
}

struct ArmingHideModel: AskModelSource {
    let inner: OnDeviceAskModel
    let marks: StopAndHideDuringAssembly
    func status() async -> AskModelStatus {
        let status = await inner.status()
        marks.arm()
        return status
    }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> { inner.stream(request) }
}

/// G2 (Gemini, round 2): a Stop during assembly wins over "nothing usable", even when assembly left every
/// passage out.
@Test func aStopDuringAssemblyWinsOverNothingUsable() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let marks = StopAndHideDuringAssembly()
    let now = askNoon(world.today)
    let model = ArmingHideModel(inner: OnDeviceAskModel(router: try askRouter(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish],
                                                                             probes: world.probes)),
                                marks: marks)
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }), model: model,
                           history: world.store, now: { now })
    let turn = AskTurn(id: "t", chatID: "c", position: 0, question: "What colour is the kite?", scope: AskScope(), asked: now)
    let answer = await engine.answer(for: turn, earlier: [], control: marks.control, emit: { _ in })
    #expect(answer.state == .stopped)
    #expect(answer.text.isEmpty)
    #expect(world.probes.apple.requests.isEmpty)
}

/// G4 (Gemini, round 2): B6's stop-word rule follows the passage's language. Spanish quotes with a content
/// word count; a quote of Spanish stop words only does not ("dos" is one, so a bare "dos" grounds nothing);
/// a number counts, alone or with its sign.
@Test func citationQuotesFollowThePassagesLanguageAndKeepNumbers() {
    func passage(_ text: String) -> RetrievedPassage {
        RetrievedPassage(IndexedPassage(recordingID: askID(1), ordinal: 0, startOffset: 0, endOffset: 9, day: "2026-11-29",
                                        date: askNoon("2026-11-29"), text: text, hash: "h", sourceRevision: nil, version: "v1"),
                         isMatch: true)
    }
    func counts(_ quote: String, in text: String) -> Bool {
        AskCitations.check("Sí [1 \"\(quote)\"].", passages: [1: passage(text)]).citations.count == 1
    }
    let spanish = "El médico dijo que la casa es azul y que pagué $90 por 5 libros y dos mapas."
    #expect(counts("el médico", in: spanish))
    #expect(counts("la casa", in: spanish))
    #expect(!counts("el", in: spanish))
    #expect(!counts("que la", in: spanish))
    #expect(counts("5", in: spanish))
    #expect(counts("$90", in: spanish))
    #expect(!counts("dos", in: spanish))
    #expect(counts("dos mapas", in: spanish))
    #expect(counts("5", in: "I paid for 5 kites."))
}

/// G5 (codex review of 843d575): with no model, Ask offers the matching passages instead. A recording marked
/// Private while the model's status was read is judged again before it is offered: its passage is neither
/// shown nor saved.
@Test func noModelNeverOffersARecordingMarkedPrivateMeanwhile() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.index.add(askID(20), day: "2026-11-28", ["The kite string is red."])
    let now = askNoon(world.today)
    let marks = world.marks
    let model = StatusHookModel(inner: OnDeviceAskModel(router: try askRouter(apple: [.text("unused"), .finish],
                                                                             unavailable: "Needs iOS 26 or later",
                                                                             probes: world.probes)),
                                onStatus: { marks.set([askID(10)]) })
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }), model: model,
                           history: world.store, now: { now })
    let turn = try #require(await collect(engine.ask("What about the kite?")).turn)
    let answer = try #require(turn.answer)
    #expect(answer.kind == .noModel("Needs iOS 26 or later"))
    #expect(answer.results.map(\.recordingID) == [askID(20)])
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(!String(describing: answer).contains("kite is blue"))
    let saved = try #require(await world.store.turn(turn.id)?.answer)
    #expect(!String(describing: saved).contains("kite is blue"))
    #expect(world.probes.apple.requests.isEmpty)
}

// MARK: Review round 3 of PR #58

/// Marks that count `late` Private from the second time they are asked about it: phrase search judged it
/// allowed, and it turned Private before the hits were judged again.
final class LateMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private let marked: Set<String>
    private let late: String
    private var askedAboutLate = 0

    init(marked: Set<String>, late: String) {
        self.marked = marked
        self.late = late
    }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock {
            var result = ids.intersection(marked)
            if ids.contains(late) {
                askedAboutLate += 1
                if askedAboutLate > 1 { result.insert(late) }
            }
            return result
        }
    }
}

/// R1 (codex review of 2308628): phrase search filled its ten places with one recording's hits and stopped
/// reading. That recording turned Private before the hits were judged again, so the places emptied while
/// later hits (an allowed recording holding the word) were never read: Ask never claims every match is
/// Private. It searches again and offers the allowed one, or says the search isn't complete.
@Test(arguments: [true, false])
func aFullPhraseScanEmptiedByALateMarkNeverClaimsAllPrivate(passageMatchIsPrivate: Bool) async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", [passageMatchIsPrivate ? "Synthetic lantern talk." : "The kite is blue."])
    let many = (0..<10).map { PhraseHit(recordingID: askID(40), offset: Double($0) * 10, snippet: "Older lantern words \($0).") }
    let phrases = ExactPhrases(hits: many + [PhraseHit(recordingID: askID(50), offset: 0, snippet: "Another lantern here.")])
    let marks = LateMarks(marked: [askID(10)], late: askID(40))
    let now = askNoon(world.today)
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }),
                           model: OnDeviceAskModel(router: try askRouter(apple: [.text("unused"), .finish], probes: world.probes)),
                           history: world.store, phrases: phrases, now: { now })
    let answer = try #require(await collect(engine.ask("lantern")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(!answer.results.contains { $0.recordingID == askID(40) })
    #expect(answer.results.map(\.recordingID) == [askID(50)] || answer.notices.contains(.searchIncomplete), "\(answer)")
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(world.probes.apple.requests.isEmpty)
}

/// An engine over `world`'s index and store, with page-range marks and a scripted Apple model.
func rangeEngine(_ world: AskWorld, _ marks: RangeMarks, _ script: [ScriptStep]) throws -> AskEngine {
    let now = askNoon(world.today)
    let ids = world.ids
    return AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }),
                     model: OnDeviceAskModel(router: try askRouter(apple: script, probes: world.probes)),
                     history: world.store, now: { now }, makeID: { ids.id() })
}

/// R2: a routine re-save (the transcript's version moves, nothing is marked) never keeps a follow-up's
/// answer out of later follow-ups: the answer drew on the recording at two readings, both allowed.
@Test func aResavedRecordingNeverKeepsAFollowUpAnswerOutLater() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-28", ["The canoe budget is ninety."])
    let marks = RangeMarks(index: world.index)
    let a = try #require(await collect(try rangeEngine(world, marks, [.text(#"ANSWER-A ninety [1 "canoe budget"]."#), .finish])
        .ask("What is the canoe budget?")).turn)
    world.index.replace(askID(10), ordinal: 0, text: "The canoe budget is ninety five.")
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-B ninety five [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget now?", chatID: a.chatID))
    #expect(sentText(world.probes.apple.requests.last).contains("ANSWER-A"))
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-C [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget again?", chatID: a.chatID))
    let request = try #require(world.probes.apple.requests.last)
    #expect(world.probes.apple.requests.count == 3)
    #expect(sentText(request).contains("ANSWER-B"))
    #expect(sentText(request).contains("ANSWER-A"))
}

/// T1: a three-turn chain over a narrowed recording. A drew on recording 10 at pages 10-15; it is
/// re-transcribed to pages 10-12, and B, asked then, carries A's text. Once pages 13-15 are Private, C's
/// request holds neither A's text nor B's, whatever B read recording 10 as.
@Test func aFollowUpCarryingAnAnswerFromNowPrivatePagesIsLeftOutLater() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-28", ["The canoe budget is ninety."])
    world.index.setRevision(askID(10), "10:15:6")
    let marks = RangeMarks(index: world.index)
    let a = try #require(await collect(try rangeEngine(world, marks, [.text(#"ANSWER-A ninety [1 "canoe budget"]."#), .finish])
        .ask("What is the canoe budget?")).turn)
    world.index.setRevision(askID(10), "10:12:3")
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-B still ninety [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget now?", chatID: a.chatID))
    #expect(sentText(world.probes.apple.requests.last).contains("ANSWER-A"))
    marks.mark(RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: 13, packet: 0),
                              end: PagePosition(page: 15, packet: PagePosition.endOfPage)))
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-C [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget again?", chatID: a.chatID))
    let request = try #require(world.probes.apple.requests.last)
    #expect(world.probes.apple.requests.count == 3)
    #expect(!sentText(request).contains("ANSWER-A"))
    #expect(!sentText(request).contains("ANSWER-B"))
    #expect(sentText(request).contains("And the canoe budget now?"))
}

/// T1, the other way: while everything stays allowed, a three-turn chain sends both earlier answers.
@Test func aThreeTurnChainSendsEveryAllowedAnswer() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-28", ["The canoe budget is ninety."])
    world.index.setRevision(askID(10), "10:15:6")
    let marks = RangeMarks(index: world.index)
    let a = try #require(await collect(try rangeEngine(world, marks, [.text(#"ANSWER-A ninety [1 "canoe budget"]."#), .finish])
        .ask("What is the canoe budget?")).turn)
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-B still ninety [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget now?", chatID: a.chatID))
    _ = await collect(try rangeEngine(world, marks, [.text(#"ANSWER-C [1 "canoe budget"]."#), .finish])
        .ask("And the canoe budget again?", chatID: a.chatID))
    let request = try #require(world.probes.apple.requests.last)
    #expect(sentText(request).contains("ANSWER-A"))
    #expect(sentText(request).contains("ANSWER-B"))
}

/// Phrase search that marks `recording` Private on its second call: after the first call returned it.
final class MarkingPhrases: PhraseSearching, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let inner: ExactPhrases
    let marks: SwitchableMarks
    let recording: String

    init(inner: ExactPhrases, marks: SwitchableMarks, recording: String) {
        self.inner = inner
        self.marks = marks
        self.recording = recording
    }

    func hasIndexOnlyRecordings() async throws -> Bool { false }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        if lock.withLock({ calls += 1; return calls }) == 2 { marks.set([recording]) }
        return try await inner.phrase(text, limit: limit)
    }
}

/// T2: a phrase hit judged allowed by the first query turns Private before the last: it is judged again
/// before it is shown, so it is neither listed nor saved, and the reply says Private matches were left out.
@Test func aPhraseHitMarkedPrivateWhileSearchingIsNeverShown() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    let phrases = MarkingPhrases(inner: ExactPhrases(hits: [PhraseHit(recordingID: askID(30), offset: 0, snippet: "Amber orchard words."),
                                                           PhraseHit(recordingID: askID(31), offset: 0, snippet: "Amber only.")]),
                                 marks: world.marks, recording: askID(30))
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let turn = try #require(await collect(engine.ask("amber orchard")).turn)
    let answer = try #require(turn.answer)
    #expect(!answer.results.contains { $0.recordingID == askID(30) })
    #expect(answer.results.map(\.recordingID) == [askID(31)])
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(!String(describing: answer).contains("Amber orchard"))
    let saved = try #require(await world.store.turn(turn.id)?.answer)
    #expect(!String(describing: saved).contains("Amber orchard"))
}

/// Phrase search during which the marks can't judge: unavailable from its first call, available again at
/// its `last`.
final class UnavailableWhilePhrasing: PhraseSearching, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let inner: ExactPhrases
    let marks: SwitchableMarks
    let reason: String
    let last: Int

    init(inner: ExactPhrases, marks: SwitchableMarks, reason: String, last: Int) {
        self.inner = inner
        self.marks = marks
        self.reason = reason
        self.last = last
    }

    func hasIndexOnlyRecordings() async throws -> Bool { false }
    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        let call = lock.withLock { calls += 1; return calls }
        if call == 1 { marks.setUnavailable(reason) }
        if call == last { marks.setUnavailable(nil) }
        return try await inner.phrase(text, limit: limit)
    }
}

/// T3: retrieval matched nothing, so it never asked whether the marks could judge. Phrase search left a hit
/// out while they couldn't, and they judge again by its last query: what phrase search saw keeps the claim
/// from being made.
@Test func marksThatCouldNotJudgeDuringPhraseSearchNeverGiveAnAllPrivateClaim() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
    world.marks.set([askID(30)])
    let reason = "Keeper is still checking new recordings. Try again in a moment."
    let phrases = UnavailableWhilePhrasing(inner: ExactPhrases(hits: [PhraseHit(recordingID: askID(30), offset: 0,
                                                                                snippet: "Amber orchard words.")]),
                                           marks: world.marks, reason: reason, last: 3)
    let engine = try world.engine(apple: [.text("unused"), .finish], phrases: phrases)
    let answer = try #require(await collect(engine.ask("amber orchard")).turn?.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.notices.contains(.marksUnavailable(reason)))
    #expect(answer.results.isEmpty)
}

/// Marks that count each of `late` Private from the second time they are asked about it, each on its own
/// count: phrase search judges it allowed once, and it has turned Private by the next judging.
final class StagedMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private let marked: Set<String>
    private let late: Set<String>
    private var asked: [String: Int] = [:]

    init(marked: Set<String>, late: Set<String>) {
        self.marked = marked
        self.late = late
    }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock {
            var result = ids.intersection(marked)
            for id in ids.intersection(late) {
                asked[id, default: 0] += 1
                if asked[id, default: 0] > 1 { result.insert(id) }
            }
            return result
        }
    }
}

/// T5 (round 3 follow-up): R1's second pass. The first scan fills its places from recording 40, which turns
/// Private before the hits are judged again; the scan run again fills them from allowed recording 41 and
/// stops before reading allowed recording 42; 41 turns Private before that scan's hits are judged again.
/// Its hits are dropped, never shown or saved, and the search counts as incomplete, so the passage match
/// being Private never becomes "nothing outside your Private recordings".
@Test func aSecondLateMarkLeavesTheRescanIncompleteAndHidden() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: "2026-11-29", ["Synthetic lantern talk."])
    let first = (0..<10).map { PhraseHit(recordingID: askID(40), offset: Double($0) * 10, snippet: "Older lantern words \($0).") }
    let second = (0..<10).map { PhraseHit(recordingID: askID(41), offset: Double($0) * 10, snippet: "Second lantern words \($0).") }
    let phrases = ExactPhrases(hits: first + second + [PhraseHit(recordingID: askID(42), offset: 0, snippet: "Third lantern here.")])
    let marks = StagedMarks(marked: [askID(10)], late: [askID(40), askID(41)])
    let now = askNoon(world.today)
    let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: marks, now: { now }),
                           model: OnDeviceAskModel(router: try askRouter(apple: [.text("unused"), .finish], probes: world.probes)),
                           history: world.store, phrases: phrases, now: { now })
    let turn = try #require(await collect(engine.ask("lantern")).turn)
    let answer = try #require(turn.answer)
    #expect(answer.kind != .allMatchesPrivate)
    #expect(!answer.results.contains { $0.recordingID == askID(41) || $0.recordingID == askID(40) }, "\(answer.results)")
    #expect(answer.notices.contains(.searchIncomplete))
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(!String(describing: answer).contains("Second lantern"))
    let saved = try #require(await world.store.turn(turn.id)?.answer)
    #expect(!String(describing: saved).contains("Second lantern"))
    #expect(!String(describing: saved).contains("Older lantern"))
    #expect(world.probes.apple.requests.isEmpty)
}

/// T6 (Mac mutation C3m-b): an earlier answer with a source but nothing recorded about what it drew on from
/// it (no reading for its only source, or for one of two) is left out of a follow-up, even while that
/// recording is allowed and unmarked: its text never reaches the model, and the left-out line stands in.
@Test func anEarlierAnswerWithASourceButNoReadingIsLeftOut() async throws {
    let world = AskWorld()
    world.index.add(askID(20), day: "2026-11-29", ["The lease deposit is two months."])
    let asked = askNoon("2026-11-29")
    let none = AskChat(id: "none", title: "Lease", created: asked, updated: asked)
    try await world.store.addQuestion(AskTurn(id: "q1", chatID: "none", position: 0, question: "Lease?", scope: AskScope(), asked: asked),
                                      newChat: none)
    try await world.store.saveAnswer(AskAnswer(id: "a1", text: "NO-READING-TEXT", kind: .model, state: .complete,
                                               sources: [askID(20)], provenance: [:], answered: asked), forTurn: "q1")
    let partial = AskChat(id: "partial", title: "Lease", created: asked, updated: asked)
    try await world.store.addQuestion(AskTurn(id: "q2", chatID: "partial", position: 0, question: "Lease again?", scope: AskScope(),
                                              asked: asked), newChat: partial)
    try await world.store.saveAnswer(AskAnswer(id: "a2", text: "HALF-READING-TEXT", kind: .model, state: .complete,
                                               sources: [askID(20), askID(30)],
                                               provenance: [askID(20): [AskSourceProvenance(revision: "20:20:1", version: "v1", span: nil)]],
                                               answered: asked), forTurn: "q2")
    for (chat, secret) in [("none", "NO-READING-TEXT"), ("partial", "HALF-READING-TEXT")] {
        let engine = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
        _ = await collect(engine.ask("And the deposit?", chatID: chat))
        let request = try #require(world.probes.apple.requests.last)
        #expect(!sentText(request).contains(secret), "\(chat)")
        #expect(sentText(request).contains(AskPromptText.answerLeftOut), "\(chat)")
    }
    #expect(world.probes.apple.requests.count == 2)
}
