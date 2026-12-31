import Foundation
@testable import PendantAssistant
import Testing

@Test(arguments: [
    "All they need to know is whether we asked", "We still need to get done",
    "I need to like get my own copy and like tell you", "need to establish a clear sight line too",
    "So I will remind you all of you", "Must be some kind of mark over there",
    "I need to be able to run a meeting and", "things that I need to have done",
    "I need to be able to use that", "We don’t need to call it a calendar",
    "prepare a small quantity", "see what is there", "see a breakdown on how that went", "check the room",
    "I need to find some lunch", "I won't need to mail those forms", "I will not call Taylor",
    "I need to send the contract and"
])
func incompleteOrNegatedSpeechIsNotAReminder(_ line: String) {
    let task = TodoExtraction.extractive(sentence: line, passage: todoPassage(0, line), timeZone: todoZone)
    #expect(task == nil)
}

@Test func aModelCannotReverseANegationByQuotingOnlyTheVerb() {
    let line = "Actually, we don’t need to call the office."
    #expect(TodoExtraction.candidate(text: "Call the office", quote: "call the office", in: line,
                                     passage: todoPassage(0, line), timeZone: todoZone) == nil)
}

@Test(arguments: ["You need to call Morgan", "I’ll send the budget by noon",
                  "Please check the house tomorrow", "I need to find the signed contract",
                  "I will remind you to file the report", "I must be at the office by nine",
                  "We need to get the slides done", "I need to get insurance quotes",
                  "I need to know the final amount by Friday", "I will see the dentist on Tuesday",
                  "Don’t forget to call the florist", "Need to call Alex", "I need to find some books by Friday"])
func aClearActionSurvivesTheReminderFilter(_ line: String) {
    let task = TodoExtraction.extractive(sentence: line, passage: todoPassage(0, line), timeZone: todoZone)
    #expect(task != nil)
}

@Test func aClippedLabelCanUseTheCompleteRecordedAction() throws {
    let source = "Before I forget, I must book the vet for the cat."
    let prefix = "Before I forget, I must book the"
    let task = TodoExtraction.candidate(text: "Model: " + prefix, quote: prefix, in: source,
                                        passage: todoPassage(0, source), timeZone: todoZone)
    let action = try #require(task)
    #expect(action.text.hasPrefix(prefix))
    #expect(action.text.contains("vet for the cat"))
    #expect(!action.text.contains("Model:"))
    #expect(TodoExtraction.candidate(text: prefix, quote: prefix, in: prefix,
                                     passage: todoPassage(0, prefix), timeZone: todoZone) == nil)
}

@Test func aFailedCommitmentResponseCannotRevealAnUncitedClaim() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: world.today, ["I will send the report tomorrow."])
    let engine = try world.engine(apple: [.text("You promised to pay for lunch."), .fail(.server(status: 500))])
    let (_, turn) = await collect(engine.ask(AskPrompts.starters[0]))
    let answer = try #require(turn?.answer)
    guard case .failed = answer.state else { Issue.record("Expected failure"); return }
    #expect(answer.text.isEmpty)
}

@Test func aSpecificCommitmentKeepsItsTopic() async throws {
    let world = AskWorld()
    world.index.add(askID(20), day: world.today, Array(repeating: "We will call Sam tomorrow.", count: 12))
    world.index.add(askID(10), day: "2026-11-28", ["I promised to send the budget."])
    let engine = try world.engine(apple: [.text("Review it."), .finish])
    _ = await collect(engine.ask("What did I promise about the budget?"))
    let request = try #require(world.probes.apple.requests.first)
    #expect(sentText(request).contains("send the budget"))
}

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
    "The storm will pass by tomorrow",
    "I will never forget you",
    "They must be lying",
    "We need to know who we really are",
    "I will send the",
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
                  "I need to talk to Jules about the contract", "I'll cancel Netflix tomorrow",
                  "I will be sending the report tomorrow", "I must be at the clinic by 9"])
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

@Test func automaticPlaybackRequiresMultipleAcousticWindowsAndNearbyBroadcastContext() {
    var sound = MeetingSignal.SoundEvidence()
    let host = "Welcome back, our next guest is here"
    #expect(!MeetingSignal.likelyPlayback(host))
    sound.observe("applause", confidence: 0.98, second: 0)
    sound.observe("crowd", confidence: 0.94, second: 0)
    sound.observe("music", confidence: 0.43, second: 1)
    #expect(!sound.supportsPlayback(host))
    sound.observe("cheering", confidence: 0.96, second: 2)
    #expect(sound.supportsPlayback(host))
    #expect(!sound.supportsPlayback("Can you remind me about our next guest?"))
    #expect(!sound.supportsPlayback("The kids are singing in the other room"))
    #expect(!sound.supportsPlayback("I will call the office tomorrow"))
    var direct = MeetingSignal.SoundEvidence()
    direct.observe("television", confidence: 0.96, second: 1)
    direct.observe("radio", confidence: 0.76, second: 2)
    #expect(!direct.supportsPlayback("A fictional speaker"))
    direct.observe("television", confidence: 0.93, second: 3)
    #expect(direct.supportsPlayback("A fictional speaker"))
    #expect(!direct.supportsPlayback("Could you get the door please?"))
}

@Test func ordinaryThanksAndLunchPlansAreNotBroadcasts() {
    let thanks = "Thanks for watching the kids. I will pay you on Friday."
    let lunch = "We'll be right back after lunch."
    for text in [thanks, lunch] {
        #expect(!MeetingSignal.likelyPlayback(text))
        #expect(!MeetingSignal.needsPlaybackEvidence(text))
    }
    #expect(MeetingSignal.hasActionDetail(thanks))
    #expect(MeetingSignal.commitment(thanks))
    #expect(MeetingSignal.needsPlaybackEvidence("Thanks for watching!"))
    #expect(MeetingSignal.needsPlaybackEvidence("We'll be right back."))
    #expect(MeetingSignal.likelyPlayback("We'll be right back after this commercial break."))
}

@Test func personalCommitmentsOutweighMusicOrTVInTheRoom() {
    var music = MeetingSignal.SoundEvidence()
    var tv = MeetingSignal.SoundEvidence()
    for second in 0...1 {
        music.observe("music", confidence: 0.97, second: second)
        tv.observe("television", confidence: 0.97, second: second)
    }
    for text in ["Welcome back! I'll pick up the prescription tomorrow.",
                 "I will call the office tomorrow.",
                 "Thanks for watching the kids. I will pay you on Friday.",
                 "We’ll bring the food tonight."] {
        #expect(MeetingSignal.commitment(text))
        #expect(MeetingSignal.isPersonalReply(text))
        #expect(!MeetingSignal.needsPlaybackEvidence(text))
        #expect(!music.supportsPlayback(text))
        #expect(!tv.supportsPlayback(text))
        #expect(!MeetingSignal.foldPlayback([true], modelSuggestsPlayback: true,
                                            includesPersonalReply: MeetingSignal.isPersonalReply(text)))
    }
    #expect(music.supportsPlayback("Thanks for watching!"))
    #expect(music.supportsPlayback("We’ll be right back."))
    #expect(!music.supportsPlayback("Thanks for watching the kids."))
    #expect(!music.supportsPlayback("We'll be right back after lunch."))
    #expect(tv.supportsPlayback("Coming up next, an interview."))
}

@Test func hostAnnouncementsAreNotPersonalPromises() {
    var music = MeetingSignal.SoundEvidence()
    var tv = MeetingSignal.SoundEvidence()
    for second in 0...1 {
        music.observe("music", confidence: 0.97, second: second)
        tv.observe("television", confidence: 0.97, second: second)
    }
    for announcement in ["Coming up next, we'll show you the highlights.",
                         "After the break, we will talk to our next guest.",
                         "We'll bring you the forecast after the break.",
                         "Stay tuned, we’ll bring you the latest updates."] {
        #expect(!MeetingSignal.commitment(announcement))
        #expect(!MeetingSignal.isPersonalReply(announcement))
        #expect(tv.supportsPlayback(announcement))
        #expect(music.supportsPlayback(announcement))
        #expect(TodoExtraction.extractive(sentence: announcement, passage: todoPassage(0, announcement),
                                          timeZone: todoZone) == nil)
    }
    for personal in ["We’ll meet after the break.",
                     "After the break we'll meet in the lobby.",
                     "After the break we will talk to our manager.",
                     "We'll show the buyers around after the break.",
                     "We will pick up our next guest at the station.",
                     "We’ll bring the food tonight.",
                     "After the break I will call the office.",
                     "Coming up next, we'll show you the highlights. I'll pick up the keys.",
                     "Stay tuned. We’ll deliver the groceries tonight."] {
        #expect(MeetingSignal.commitment(personal))
        #expect(MeetingSignal.isPersonalReply(personal))
        #expect(!tv.supportsPlayback(personal))
        #expect(!music.supportsPlayback(personal))
    }
}

@Test(arguments: ["After the break we will finalize the forecast.",
                  "After the break we'll go over the headlines.",
                  "We’ll review the highlights after the break.",
                  "After the break we'll show you the latest designs.",
                  "We'll bring you the latest contract draft after the break.",
                  "After the break we will show you the news feed redesign.",
                  "We'll show you the forecast model after the break.",
                  "After the break we'll show you the highlights of our proposal.",
                  "We'll meet our next guest at noon.",
                  "Stay tuned, we'll send the address tonight."])
func workPlansStayPersonalEvenWithBackgroundSound(_ plan: String) {
    var tv = MeetingSignal.SoundEvidence()
    var music = MeetingSignal.SoundEvidence()
    for second in 0...1 {
        tv.observe("television", confidence: 0.97, second: second)
        music.observe("music", confidence: 0.97, second: second)
    }
    #expect(MeetingSignal.commitment(plan))
    #expect(MeetingSignal.isPersonalReply(plan))
    #expect(!tv.supportsPlayback(plan))
    #expect(!music.supportsPlayback(plan))
    #expect(TodoExtraction.extractive(sentence: plan, passage: todoPassage(0, plan), timeZone: todoZone) != nil)
}

@Test func personalPromisesAfterEverydayThanksReachCommitmentSearch() async throws {
    let world = AskWorld()
    world.index.add(askID(10), day: world.today, ["Thanks for watching the kids. I will pay you on Friday."])
    let engine = try world.engine(apple: [.text(#"Pay on Friday [1 "pay you on Friday"]."#), .finish])
    _ = await collect(engine.ask("What did I agree to this week?"))
    let request = try #require(world.probes.apple.requests.first)
    #expect(sentText(request).contains("pay you on Friday"))
}

@Test func ambiguousSpeechAndMixedConversationsStayVisible() {
    for line in ["I’ll cancel Netflix tomorrow", "Please turn off the TV", "The music was great",
                 "Can you bring that back to me?", "I saw the news on television."] {
        #expect(!MeetingSignal.likelyPlayback(line))
    }
    #expect(MeetingSignal.likelyPlayback("This episode is sponsored by the local studio."))
    #expect(!MeetingSignal.commitment("Viewer discretion is advised. I will send the files."))
    #expect(!MeetingSignal.foldPlayback([true, false], modelSuggestsPlayback: false, includesPersonalReply: false))
    #expect(!MeetingSignal.foldPlayback([true, true, false], modelSuggestsPlayback: true, includesPersonalReply: true))
    #expect(MeetingSignal.foldPlayback([true, true, false], modelSuggestsPlayback: false, includesPersonalReply: false))
    #expect(MeetingSignal.foldPlayback([true], modelSuggestsPlayback: false, includesPersonalReply: false))
    #expect(!MeetingSignal.foldPlayback([], modelSuggestsPlayback: true, includesPersonalReply: false))
}

@Test func automaticHintsAreBoundedSeparateAndDoNotStartTVMode() throws {
    let id = "playback-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let start = todoDate()
    let first = DateInterval(start: start.addingTimeInterval(5), duration: 4)
    let overlap = DateInterval(start: start.addingTimeInterval(7), duration: 6)
    let distant = DateInterval(start: start.addingTimeInterval(21), duration: 5)
    let oversized = DateInterval(start: start.addingTimeInterval(30), duration: 1200)
    PlaybackTimes.replaceDetections(for: start, with: [oversized, first, overlap, distant], defaults: defaults)
    let hints = PlaybackTimes.load(defaults)
    #expect(!hints.watching(at: first.start))
    #expect(!hints.ownerMarked(from: first.start, through: overlap.end))
    #expect(hints.contains(first.start))
    #expect(hints.contains(first.end))
    #expect(!hints.contains(overlap.end))
    #expect(hints.contains(distant.start))
    #expect(!hints.contains(oversized.start))
    let manual = try JSONDecoder().decode(PlaybackTimes.self, from: JSONEncoder().encode(hints))
    #expect(!manual.contains(first.start))
    PlaybackTimes.replaceDetections(for: start, with: [], defaults: defaults)
    #expect(!PlaybackTimes.load(defaults).contains(first.start))
}
