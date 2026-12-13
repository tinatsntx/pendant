import Foundation
import Testing
@testable import PendantAssistant

@Test func aWorkSignalCannotOverridePlayback() {
    #expect(!MeetingAutomation.soundsLikeWork(["Previously on the adventures", "I will send the package tomorrow."]))
    #expect(!MeetingAutomation.soundsLikeWork(["I will send the package tomorrow.", "Subtitles by Synthetic Studio"]))
    #expect(!MeetingAutomation.soundsLikeWork(["The next station is Central.", "Doors will open on the right."]))
    #expect(!MeetingAutomation.soundsLikeWork(["You are right but I will"]))
    #expect(MeetingAutomation.soundsLikeWork(["We approved the budget."]))
    #expect(MeetingAutomation.soundsLikeWork(["I'll send the estimate today."]))
}

@Test func shortcutsCannotReadTheBacklogOrRepeatARegroupedMeeting() throws {
    let start = todoDate()
    let end = start.addingTimeInterval(300)
    let since = start.timeIntervalSince1970
    let now = end.addingTimeInterval(120)
    var book = MeetingAutomation()
    var tv = PlaybackTimes()
    #expect(!book.eligible(start: start, end: end, since: 0, now: now, playback: tv))
    #expect(!book.eligible(start: start, end: end, since: since + 1, now: now, playback: tv))
    #expect(!book.eligible(start: start, end: end, since: since, now: now.addingTimeInterval(-1), playback: tv))
    #expect(!book.eligible(start: start, end: end, since: since, now: start.addingTimeInterval(86401), playback: tv))
    #expect(book.reserve("A", start: start, end: end, since: since, now: now, playback: tv) != nil)
    #expect(book.reserve("B", start: end.addingTimeInterval(-1), end: end, since: since, now: now, playback: tv) == nil)
    tv.setWatching(true, at: end)
    #expect(!book.eligible(start: now, end: now, since: since, now: now.addingTimeInterval(180), playback: tv))
}

@Test func notesRequireTheExactUnexpiredTicketAndReverifiedTextOnce() throws {
    let start = todoDate()
    let since = start.timeIntervalSince1970
    let now = start.addingTimeInterval(600)
    var book = MeetingAutomation()
    let reserved = book.reserve("A", start: start, end: start.addingTimeInterval(300),
                                since: since, now: now, playback: PlaybackTimes())
    let entry = try #require(reserved)
    let original = entry.wrap("verified")
    book = try JSONDecoder().decode(MeetingAutomation.self, from: JSONEncoder().encode(book))
    #expect(book.pending(original, since: 0, now: now) == nil)
    #expect(book.pending(original, since: since + 1, now: now) == nil)
    #expect(book.pending(original, since: since, now: now.addingTimeInterval(3600)) == nil)
    #expect(book.pending("made up", since: since, now: now) == nil)
    func save(_ text: String, _ id: String, _ draft: String, tv: PlaybackTimes = PlaybackTimes()) -> Bool {
        book.finish(original: original, verified: text, fingerprint: id, draft: draft,
                    since: since, now: now, playback: tv)
    }
    #expect(!save("edited", "A", "reply"))
    #expect(!save("verified", "B", "reply"))
    #expect(!save("verified", "A", " "))
    #expect(!save("verified", "A", String(repeating: "a", count: 24001)))
    var tv = PlaybackTimes()
    tv.setWatching(true, at: start)
    #expect(!save("verified", "A", "reply", tv: tv))
    #expect(save("verified", "A", "reply"))
    #expect(!save("verified", "A", "replace"))
    #expect(book.entries.first?.draft == "reply")
}
