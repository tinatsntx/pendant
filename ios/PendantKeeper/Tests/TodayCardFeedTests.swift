import Foundation
import PendantTodayListing
import XCTest

/// Phase 2b: what Today's day page shows for its conversation cards (`TodayCardFeed`). Synthetic data only.
final class TodayCardFeedTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 820_000_000)

    private func card(_ index: Int, minutes: Double = 20, _ notes: TodayCard.Notes) -> TodayCard {
        let begin = start.addingTimeInterval(Double(index) * 3_600)
        return TodayCard(id: "card-\(index)", start: begin, end: begin.addingTimeInterval(minutes * 60),
                         firstPassage: TodayPassageLink(recordingID: "rec-\(index)", offset: Double(index) * 10), notes: notes)
    }

    private func written(_ title: String, topics: [TodayCardTopic] = [], byModel: Bool = true) -> TodayCard.Notes {
        .written(title: title, summary: "\(title) summary.", topics: topics, byModel: byModel)
    }

    /// Three internal gaps in a day are four conversations: the feed shows four cards, in order.
    func testFourConversationsAreFourCards() {
        let cards = (0..<4).map { card($0, written("Talk \($0)")) }
        let page = TodayCardFeed.page(.cards(cards), privacy: .current)
        XCTAssertEqual(page.rows.map(\.id), ["card-0", "card-1", "card-2", "card-3"])
        XCTAssertEqual(page.rows.map(\.title), ["Talk 0", "Talk 1", "Talk 2", "Talk 3"])
        XCTAssertNil(page.notice)
    }

    /// A topic row plays from its own first passage; the card plays from the conversation's first passage.
    func testTopicRowsPlayFromTheirFirstPassage() {
        let topic = TodayCardTopic(title: "Lantern budget", passage: TodayPassageLink(recordingID: "rec-0", offset: 60))
        let row = TodayCardFeed.page(.cards([card(0, written("Planning", topics: [topic]))]), privacy: .current).rows[0]
        XCTAssertEqual(row.topics, [topic])
        XCTAssertEqual(row.topics.first?.passage, TodayPassageLink(recordingID: "rec-0", offset: 60))
        XCTAssertEqual(row.playsFrom, TodayPassageLink(recordingID: "rec-0", offset: 0))
    }

    /// A Private card shows its time and duration only: no title, summary, topics or playback.
    func testAPrivateCardShowsTimeAndDurationOnly() {
        let row = TodayCardFeed.page(.cards([card(0, minutes: 28, .private)]), privacy: .current).rows[0]
        XCTAssertTrue(row.isPrivate)
        XCTAssertNil(row.title)
        XCTAssertNil(row.summary)
        XCTAssertTrue(row.topics.isEmpty)
        XCTAssertNil(row.playsFrom)
        XCTAssertEqual(row.duration, "28 minutes")
        XCTAssertEqual(row.start, start)
        XCTAssertEqual(row.end, start.addingTimeInterval(28 * 60))
        XCTAssertEqual(row.status, TodayCardFeed.privateStatus)
    }

    /// Cards read before a mark change was asked for, or while the marks cannot be read, show time and
    /// duration only, whatever they hold: privacy fails closed.
    func testCardsShowNoTextUnlessReadUnderTheMarksNow() {
        let topic = TodayCardTopic(title: "Ferry", passage: TodayPassageLink(recordingID: "rec-1", offset: 5))
        let cards = [card(0, written("Lanterns")), card(1, written("Ferry times", topics: [topic], byModel: false)),
                     card(2, .notWritten), card(3, .private)]
        for (privacy, status) in [(TodayCardFeed.Privacy.changing, TodayCardFeed.changingStatus),
                                  (.unknown, TodayCardFeed.unknownStatus)] {
            let page = TodayCardFeed.page(.cards(cards), privacy: privacy)
            XCTAssertEqual(page.rows.count, 4)
            for row in page.rows {
                XCTAssertNil(row.title, "\(privacy)")
                XCTAssertNil(row.summary, "\(privacy)")
                XCTAssertTrue(row.topics.isEmpty, "\(privacy)")
                XCTAssertNil(row.playsFrom, "\(privacy)")
                XCTAssertFalse(row.duration.isEmpty)
            }
            // Every card, the one read as Private included: marks that cannot judge read every card as Private,
            // so none is labelled Private until the marks are read again (review of PR #56).
            XCTAssertEqual(page.rows.map(\.status), Array(repeating: status, count: 4))
            XCTAssertEqual(page.rows.map(\.isPrivate), Array(repeating: false, count: 4))
            // The passages stay listed while the cards cannot be trusted.
            XCTAssertEqual(page.passages, .listed)
        }
    }

    /// Notes picked from the transcript say so plainly; the model's say who wrote them.
    /// Review round 1 of PR #56 (B5): extractive notes say only where they came from. A phone with the model
    /// gets them too when the model's answer could not be used, so they must not say no model was available.
    func testExtractiveNotesSayOnlyWhereTheyCameFrom() {
        XCTAssertEqual(TodayCardFeed.extractiveStatus, "Picked from the transcript.")
        XCTAssertFalse(TodayCardFeed.extractiveStatus.contains("model"))
    }

    func testExtractiveNotesAreMarkedPlainly() {
        let rows = TodayCardFeed.page(.cards([card(0, written("A", byModel: false)), card(1, written("B"))]), privacy: .current).rows
        XCTAssertEqual(rows.map(\.status), [TodayCardFeed.extractiveStatus, TodayCardFeed.modelStatus])
        XCTAssertNotEqual(TodayCardFeed.extractiveStatus, TodayCardFeed.modelStatus)
    }

    /// Cards not written yet show their time and duration, play from their start, and leave the day's
    /// passages listed, so Today is never empty while transcripts exist.
    func testCardsNotReadyYetKeepThePassagesListed() {
        let page = TodayCardFeed.page(.cards([card(0, written("Lanterns")), card(1, .notWritten), card(2, .writing)]),
                                      privacy: .current)
        XCTAssertEqual(page.passages, .listed)
        XCTAssertEqual(page.notice, TodayCardFeed.notReadyNotice)
        XCTAssertEqual(page.rows.map(\.status), [TodayCardFeed.modelStatus, TodayCardFeed.notWrittenStatus,
                                                 TodayCardFeed.writingStatus])
        XCTAssertEqual(page.rows[1].playsFrom, TodayPassageLink(recordingID: "rec-1", offset: 10))
        XCTAssertNil(page.rows[1].title)
    }

    /// Once every card has notes or is Private, the passages are folded behind a row, never removed.
    func testCardsCoveringTheDayFoldThePassages() {
        XCTAssertEqual(TodayCardFeed.page(.cards([card(0, written("A")), card(1, .private)]), privacy: .current).passages, .folded)
        XCTAssertEqual(TodayCardFeed.page(.cards([]), privacy: .current).passages, .listed)
        XCTAssertEqual(TodayCardFeed.page(.loading, privacy: .current).passages, .listed)
    }

    /// Cards that cannot be read (a locked cache, a day that cannot be read) show no card at all: Today keeps
    /// its content from before cards, with a plain note.
    func testUnavailableCardsFallBackToTheDaysContent() {
        let page = TodayCardFeed.page(.unavailable, privacy: .current)
        XCTAssertTrue(page.rows.isEmpty)
        XCTAssertEqual(page.notice, TodayCardFeed.unavailableNotice)
        XCTAssertEqual(page.passages, .listed)
        let loading = TodayCardFeed.page(.loading, privacy: .current)
        XCTAssertTrue(loading.rows.isEmpty)
        XCTAssertNil(loading.notice)
        XCTAssertEqual(loading.passages, .listed)
    }

    func testDurationText() {
        XCTAssertEqual(TodayCardFeed.durationText(0), "Under a minute")
        XCTAssertEqual(TodayCardFeed.durationText(29), "Under a minute")
        XCTAssertEqual(TodayCardFeed.durationText(60), "1 minute")
        XCTAssertEqual(TodayCardFeed.durationText(28 * 60 + 10), "28 minutes")
        XCTAssertEqual(TodayCardFeed.durationText(3_600), "1 hour")
        XCTAssertEqual(TodayCardFeed.durationText(2 * 3_600 + 5 * 60), "2 hours 5 minutes")
        XCTAssertEqual(TodayCardFeed.durationText(-5), "Under a minute")
        XCTAssertEqual(TodayCardFeed.durationText(.infinity), "Under a minute")
        XCTAssertEqual(TodayCardFeed.durationText(.nan), "Under a minute")
    }

    /// VoiceOver reads each card's time, title (or that it is Private or has no notes) and duration.
    func testVoiceOverReadsTimeTitleAndDuration() {
        let rows = TodayCardFeed.page(.cards([card(0, minutes: 28, written("Lanterns")), card(1, .private), card(2, .notWritten)]),
                                      privacy: .current).rows
        XCTAssertEqual(TodayCardFeed.accessibilityLabel(rows[0], timeRange: "9:00 AM to 9:28 AM"),
                       "9:00 AM to 9:28 AM, Lanterns, 28 minutes")
        XCTAssertEqual(TodayCardFeed.accessibilityLabel(rows[1], timeRange: "10:00 AM to 10:20 AM"),
                       "10:00 AM to 10:20 AM, Private conversation, 20 minutes")
        XCTAssertEqual(TodayCardFeed.accessibilityLabel(rows[2], timeRange: "11:00 AM to 11:20 AM"),
                       "11:00 AM to 11:20 AM, Conversation without notes, 20 minutes")
        // Review round 1 of PR #56 (B8): the value reads a card's summary and status; a Private card's is empty.
        XCTAssertEqual(TodayCardFeed.accessibilityValue(rows[0]), "Lanterns summary. " + TodayCardFeed.modelStatus)
        XCTAssertEqual(TodayCardFeed.accessibilityValue(rows[1]), "")
        XCTAssertEqual(TodayCardFeed.accessibilityValue(rows[2]), TodayCardFeed.notWrittenStatus)
    }

    /// B8: a card shown with time and duration only (marks changing or unable to judge) reads no card text:
    /// neither its label nor its value holds its title, summary or topics, whatever the card holds.
    func testVoiceOverReadsNoCardTextUnlessTheMarksAreCurrent() {
        let topic = TodayCardTopic(title: "Ferry timetable", passage: TodayPassageLink(recordingID: "rec-0", offset: 5))
        let cards = [card(0, written("Lanterns", topics: [topic])), card(1, .private), card(2, .notWritten)]
        for (privacy, status) in [(TodayCardFeed.Privacy.changing, TodayCardFeed.changingStatus),
                                  (.unknown, TodayCardFeed.unknownStatus)] {
            for row in TodayCardFeed.page(.cards(cards), privacy: privacy).rows {
                let label = TodayCardFeed.accessibilityLabel(row, timeRange: "9:00 AM to 9:20 AM")
                let value = TodayCardFeed.accessibilityValue(row)
                XCTAssertEqual(label, "9:00 AM to 9:20 AM, Conversation without notes, \(row.duration)", "\(privacy)")
                XCTAssertEqual(value, status, "\(privacy)")
                for word in ["Lanterns", "summary", "Ferry"] {
                    XCTAssertFalse(label.contains(word) || value.contains(word), "\(privacy): \(word)")
                }
            }
        }
    }

    /// B9a: the cards are trusted only when the host's marks could be read, the read was judged, and it was
    /// made under the current privacy revision; every other combination shows time and duration only.
    func testThePageIsTrustedOnlyForAJudgedReadUnderTheMarksNow() {
        for readable in [false, true] {
            for judged in [false, true] {
                for readUnder in [nil, 3, 4] as [Int?] {
                    let privacy = TodayCardFeed.privacy(readable: readable, judged: judged, readUnder: readUnder, current: 4)
                    let expected: TodayCardFeed.Privacy
                    if !readable || !judged || readUnder == nil { expected = .unknown }
                    else { expected = readUnder == 4 ? .current : .changing }
                    XCTAssertEqual(privacy, expected, "readable \(readable), judged \(judged), read under \(String(describing: readUnder))")
                }
            }
        }
    }

    /// B9b: Today reads again (checked every 30 seconds in the foreground) after a read while some cards have no
    /// notes, the cards are unavailable, the marks could not judge them, or a charge run may have rewritten them;
    /// never before the first read, and not while every card has notes under the marks now and no run has
    /// written since.
    func testTodayReadsAgainOnlyWhileTheCardsAreIncomplete() {
        let done = TodayCardFeed.page(.cards([card(0, written("A")), card(1, .private)]), privacy: .current)
        let waiting = TodayCardFeed.page(.cards([card(0, written("A")), card(1, .notWritten)]), privacy: .current)
        let unavailable = TodayCardFeed.page(.unavailable, privacy: .current)
        let unjudged = TodayCardFeed.page(.cards([card(0, .private)]), privacy: .unknown)
        XCTAssertFalse(TodayCardFeed.readsAgain(done, privacy: .current, hasRead: true, cardsWritten: false))
        XCTAssertTrue(TodayCardFeed.readsAgain(waiting, privacy: .current, hasRead: true, cardsWritten: false))
        XCTAssertTrue(TodayCardFeed.readsAgain(unavailable, privacy: .current, hasRead: true, cardsWritten: false))
        XCTAssertTrue(TodayCardFeed.readsAgain(unjudged, privacy: .unknown, hasRead: true, cardsWritten: false))
        for page in [done, waiting, unavailable, unjudged] {
            for written in [false, true] {
                XCTAssertFalse(TodayCardFeed.readsAgain(page, privacy: .unknown, hasRead: false, cardsWritten: written))
            }
        }
        // A read under an older revision is replaced by the read the revision change starts, not by the poll.
        XCTAssertFalse(TodayCardFeed.readsAgain(TodayCardFeed.page(.cards([card(0, written("A"))]), privacy: .changing),
                                                privacy: .changing, hasRead: true, cardsWritten: false))
    }

    /// Codex review of d0c153c: a day whose cards all have notes is read again once a charge run may have
    /// rewritten them (an extractive card upgraded to the model's notes): while a run is running, and once
    /// after another run has ended. Nothing while no run has run since the read.
    func testCompleteCardsAreReadAgainAfterAChargeRunWrites() {
        let done = TodayCardFeed.page(.cards([card(0, written("A", byModel: false))]), privacy: .current)
        let read = TodayCardFeed.CardWrites(finishedRuns: 4, running: false)
        let same = TodayCardFeed.CardWrites(finishedRuns: 4, running: false)
        let running = TodayCardFeed.CardWrites(finishedRuns: 4, running: true)
        let ended = TodayCardFeed.CardWrites(finishedRuns: 5, running: false)
        XCTAssertFalse(TodayCardFeed.cardsMayHaveChanged(since: read, now: same))
        XCTAssertTrue(TodayCardFeed.cardsMayHaveChanged(since: read, now: running))
        XCTAssertTrue(TodayCardFeed.cardsMayHaveChanged(since: read, now: ended))
        XCTAssertTrue(TodayCardFeed.cardsMayHaveChanged(since: nil, now: same))
        XCTAssertFalse(TodayCardFeed.readsAgain(done, privacy: .current, hasRead: true,
                                                cardsWritten: TodayCardFeed.cardsMayHaveChanged(since: read, now: same)))
        XCTAssertTrue(TodayCardFeed.readsAgain(done, privacy: .current, hasRead: true,
                                               cardsWritten: TodayCardFeed.cardsMayHaveChanged(since: read, now: ended)))
    }

    /// B6: callers that arrive while the shared run is under way wait for it; a caller after it ends starts another.
    func testASharedRunServesEveryCallerThatArrivesWhileItRuns() async {
        let counter = RunCounter()
        // Each run lasts a second, far longer than eight callers take to arrive.
        let shared = TodaySharedRun {
            await counter.started()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { await shared.run() } }
        }
        let first = await counter.runs
        XCTAssertEqual(first, 1)
        await shared.run()
        let second = await counter.runs
        XCTAssertEqual(second, 2)
    }

    /// Clean-room: the card wording is Keeper's own, with no other product's names.
    func testCardWordingIsKeepersOwn() {
        let strings = [TodayCardFeed.modelStatus, TodayCardFeed.extractiveStatus, TodayCardFeed.writingStatus,
                       TodayCardFeed.notWrittenStatus, TodayCardFeed.privateStatus, TodayCardFeed.changingStatus,
                       TodayCardFeed.unknownStatus, TodayCardFeed.unavailableNotice, TodayCardFeed.notReadyNotice]
        for text in strings { XCTAssertFalse(text.localizedCaseInsensitiveContains("limitless"), text) }
    }
}

/// Counts the shared run's runs.
private actor RunCounter {
    private(set) var runs = 0
    func started() { runs += 1 }
}
