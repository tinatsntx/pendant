import Foundation
@testable import PendantAssistant
import Testing

@Test func tvModeUsesTheTimeOfSpeechAndExpiresWithoutAStop() throws {
    var state = PlaybackTimes()
    let time = todoDate()
    #expect(!state.contains(time))
    state.setWatching(true, at: time)
    state.setWatching(true, at: time.addingTimeInterval(300))
    #expect(state.contains(time))
    #expect(!state.contains(time.addingTimeInterval(4 * 3600)))
    state.setWatching(false, at: time.addingTimeInterval(600))
    let saved = try JSONDecoder().decode(PlaybackTimes.self, from: JSONEncoder().encode(state))
    #expect(saved.contains(time.addingTimeInterval(599)))
    #expect(!saved.contains(time.addingTimeInterval(600)))
    #expect(saved.overlaps(from: time.addingTimeInterval(-300), through: time.addingTimeInterval(1200)))
    #expect(!saved.overlaps(from: time.addingTimeInterval(600), through: time.addingTimeInterval(1200)))
}

@Test func aMadeUpCommitmentIsNotShownOrStreamed() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: world.today, ["I'll send the report tomorrow."])
    let engine = try world.engine(apple: [.text("You promised to pay for lunch."), .finish])
    let (events, turn) = await collect(engine.ask("What did I agree to this week?"))
    let answer = try #require(turn?.answer)
    #expect(!events.contains(.text("You promised to pay for lunch.")))
    #expect(!answer.text.contains("lunch"))
    #expect(answer.results.first?.recordingID == askID(10))
}

@Test(arguments: [
    "You are both correct but I will",
    "We all need to find where we belong",
    "Some pass and they must be mistaken",
    "I know need to talk",
    "Next stop, Central. Doors will open to the left",
    "Previously on The Lighthouse, I will deliver the parcel",
    "We need to"
])
func speechWithoutAnActionDoesNotMakeAReminder(_ line: String) {
    let source = todoPassage(0, line)
    #expect(TodoExtraction.extractive(sentence: line, passage: source, timeZone: todoZone) == nil)
    #expect(TodoExtraction.candidate(text: line, quote: line, in: line, passage: source, timeZone: todoZone) == nil)
}

@Test(arguments: ["I will send the signed estimate by Friday", "We must call the bank",
                  "I need to talk to Jules about the contract", "I'll cancel Netflix tomorrow"])
func concreteActionsRemainAvailable(_ line: String) {
    #expect(TodoExtraction.extractive(sentence: line, passage: todoPassage(0, line), timeZone: todoZone) != nil)
}

@Test func weeklyCommitmentsIgnoreAnnouncements() async throws {
    let world = AskWorld()
    world.index.add(askID(20), day: world.today, Array(repeating: "Central Station, doors will open to the left.", count: 9))
    let prompt = try #require(AskPrompts.starters.first { $0.id == "agreed-this-week" })
    let engine = try world.engine(apple: [.text("Doors will open."), .finish])
    let (_, turn) = await collect(engine.ask(prompt))
    let answer = try #require(turn?.answer)
    #expect(answer.results.isEmpty)
    #expect(!answer.text.contains("Doors"))
    #expect(answer.kind == .nothingFound)
    #expect(world.probes.apple.requests.isEmpty)
}

@Test func announcementsCannotCrowdOutARealPromise() async throws {
    let world = AskWorld()
    world.index.add(askID(20), day: world.today, Array(repeating: "Doors will open to the right.", count: 10))
    world.index.add(askID(10), day: "2026-11-28", ["I will mail the estimate on Tuesday."])
    let engine = try world.engine(apple: [.text(#"Mail the estimate [1 "mail the estimate"]."#), .finish])
    let (_, turn) = await collect(engine.ask(AskPrompts.starters[0]))
    let request = try #require(world.probes.apple.requests.first)
    #expect(!sentText(request).contains("Doors will"))
    #expect(sentText(request).contains("mail the estimate"))
    #expect(turn?.answer?.citations.first?.recordingID == askID(10))
}
