import Foundation
import XCTest

/// Review round 1 of PR #56: guards on Today's card wiring that cannot be compiled or run on Linux (SwiftUI and
/// the Keeper app). They read the source and fail if a fix is undone.
final class TodayCardsSourceGuardTests: XCTestCase {
    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private var todayView: String { get throws { try read("PendantTranscripts/Sources/PendantTranscriptsUI/TodayView.swift") } }
    private var cardViews: String { get throws { try read("PendantTranscripts/Sources/PendantTranscriptsUI/TodayConversationCards.swift") } }

    /// The text from `start` up to `end`, which must both be present.
    private func section(_ text: String, from start: String, to end: String,
                         file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let lower = text.range(of: start) else {
            XCTFail("Missing \(start)", file: file, line: line)
            return ""
        }
        guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else {
            XCTFail("Missing \(end) after \(start)", file: file, line: line)
            return ""
        }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    /// B1: reading the marks again (every return to the foreground) moves the privacy revision only when what
    /// the cards are judged by changed: the first read, other marks, or another problem. A mark request still
    /// moves it at once (`ConversationCardsSourceGuardTests`). The passages' expansion is kept in state.
    func testReadingTheSameMarksAgainLeavesTheCardsShown() throws {
        let handoff = try read("PendantKeeper/App/KeeperHandoff.swift")
        let apply = section(handoff, from: "private func apply(_ loaded: Loaded, written: Int)", to: "\n    }\n")
        XCTAssertTrue(apply.contains("let wasLoaded = marksLoaded, previousMarks = self.marks, previousProblem = marksProblem"))
        XCTAssertTrue(apply.contains("if !wasLoaded || self.marks != previousMarks || marksProblem != previousProblem { privacyRevision += 1 }"))
        XCTAssertFalse(apply.contains("\n        privacyRevision += 1\n"), "unconditional bump")
        XCTAssertEqual(apply.components(separatedBy: "privacyRevision += 1").count - 1, 1)

        let today = try todayView
        XCTAssertTrue(today.contains("@State private var passagesExpanded = false"))
        XCTAssertTrue(today.contains(#"DisclosureGroup("All passages (\(detail.passages.count))", isExpanded: $passagesExpanded)"#))
    }

    /// B2 and B9b: Today reads cards only in the foreground: on a transcript change, and every 30 seconds while
    /// `TodayCardFeed.readsAgain` says so, which includes a charge run that may have rewritten the cards (Codex
    /// review of d0c153c). The check between reads costs no I/O; the reads share `readCards`.
    func testCardReadsRunOnlyInTheForeground() throws {
        let today = try todayView
        let reload = section(today, from: ".task(id: CardReload(day: day, revision: cards?.privacyRevision, active: scenePhase == .active)) {",
                             to: "for await _ in await store.updates(includeStatus: false, on: day) {")
        XCTAssertEqual(today.components(separatedBy: "store.updates(includeStatus: false, on: day)").count - 1, 2)
        XCTAssertTrue(reload.contains("guard let loader = cards?.loader, let revision = cards?.privacyRevision, scenePhase == .active else { return }"))

        XCTAssertTrue(today.contains(".task(id: CardPoll(day: day, revision: cards?.privacyRevision, active: scenePhase == .active)) {"))
        let poll = section(today, from: ".task(id: CardPoll(", to: "\n        }\n")
        XCTAssertTrue(poll.contains("guard let loader = cards?.loader, let revision = cards?.privacyRevision, scenePhase == .active else { return }"))
        XCTAssertTrue(poll.contains("try? await Task.sleep(for: .seconds(30))\n                guard !Task.isCancelled else { return }\n                if cardsWaiting(loader) { await readCards(loader, under: revision) }"))
        let waiting = section(today, from: "private func cardsWaiting(_ loader: TodayCardsLoader) -> Bool {", to: "\n    }\n")
        XCTAssertTrue(waiting.contains("TodayCardFeed.cardsMayHaveChanged(since: cardsReadAt, now: loader.writes())"))
        XCTAssertTrue(waiting.contains("TodayCardFeed.readsAgain(page, privacy: cardPrivacy(cards), hasRead: cardsReadUnder != nil, cardsWritten: written)"))
        let read = section(today, from: "private func readCards(_ loader: TodayCardsLoader, under revision: Int) async {", to: "\n    }\n")
        XCTAssertTrue(read.contains("cardsReadAt = read.writes"))
    }

    /// B9a: the page's privacy comes from the Linux-tested `TodayCardFeed.privacy`.
    func testTheCardsPrivacyIsDecidedByTheFeed() throws {
        let today = try todayView
        let page = section(today, from: "private var cardPage: TodayCardFeed.Page? {", to: "\n    }\n")
        XCTAssertTrue(page.contains("return TodayCardFeed.page(cardSource, privacy: cardPrivacy(cards))"))
        let privacy = section(today, from: "private func cardPrivacy(_ cards: TodayCards) -> TodayCardFeed.Privacy {", to: "\n    }\n")
        XCTAssertTrue(privacy.contains("TodayCardFeed.privacy(readable: cards.privacyReadable, judged: cardsPrivacyKnown,\n"))
        XCTAssertTrue(privacy.contains("readUnder: cardsReadUnder, current: cards.privacyRevision)"))
        XCTAssertFalse(today.contains("? .current : .changing"))
    }

    /// B6: every day page's read shares one privacy-index refresh in flight.
    func testTodaysPrivacyIndexRefreshesAreShared() throws {
        let automation = try read("PendantKeeper/App/KeeperAutomation.swift")
        XCTAssertTrue(automation.contains("nonisolated static let todayPrivacyRefresh = TodayCardsRefresh { await KeeperMedia.ensurePrivacyIndex() }"))
        let loader = section(automation, from: "nonisolated static func todayCards(store: TranscriptStore)", to: "\n    }\n")
        XCTAssertTrue(loader.contains("if await marks.unavailable() != nil { await todayPrivacyRefresh.run() }"))
        XCTAssertFalse(loader.contains("ensurePrivacyIndex"))
    }

    /// Review round 2 (S1): a read whose caller was cancelled during the shared refresh (Today left the
    /// foreground) stops right after it, before the cache is opened or the day read.
    func testACancelledReadStopsBeforeOpeningTheCache() throws {
        let views = try cardViews
        let load = section(views, from: "            let cards = await reader()\n", to: "            return Read(source: read.source,")
        let check = "guard !Task.isCancelled else { return Read(source: .loading, privacyKnown: false, writes: started) }"
        XCTAssertTrue(load.contains(check), "no cancellation check after the host's refresh")
        guard let checked = load.range(of: check), let read = load.range(of: "await Self.read(cards, day: day)") else { return }
        XCTAssertLessThan(checked.lowerBound, read.lowerBound)
    }

    /// B7 and B8: topic rows are told apart by position, so a repeated topic is two rows; VoiceOver reads a
    /// card's summary and status as its value.
    func testCardRowsHaveStableIDsAndReadTheirNotes() throws {
        let views = try cardViews
        XCTAssertFalse(views.contains(#"ForEach(row.topics, id: \.self)"#))
        XCTAssertTrue(views.contains(#"ForEach(Array(row.topics.enumerated()), id: \.offset) { _, topic in"#))
        XCTAssertTrue(views.contains(".accessibilityValue(TodayCardFeed.accessibilityValue(row))"))
    }
}
