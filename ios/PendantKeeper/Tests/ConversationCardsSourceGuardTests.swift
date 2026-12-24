import Foundation
import XCTest

/// Regression guards on the app code that removes conversation-card text as a Private mark is saved, which
/// cannot be compiled or run on Linux (PR #49, review round 3, R3-2 and R3-6a). They read the source and fail
/// if the removal stops following the mark's write, moves onto the main actor, logs anything but a fixed
/// message, or stops refreshing the privacy index before it judges the marks.
final class ConversationCardsSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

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

    private func offset(of needle: String, in text: String, file: StaticString = #filePath, line: UInt = #line) -> Int {
        guard let range = text.range(of: needle) else {
            XCTFail("Missing \(needle)", file: file, line: line)
            return -1
        }
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private func removal() throws -> String {
        section(try source("KeeperAutomation.swift"), from: "nonisolated static func removeConversationCardsNowPrivate()",
                to: "\n    }\n")
    }

    /// Saving a mark that makes something Private removes the cards it makes Private, once the mark is
    /// written, so the removal judges the new marks. Clearing a mark removes nothing.
    func testSavingAPrivateMarkRemovesItsCardsAfterTheWrite() throws {
        let handoff = try source("KeeperHandoff.swift")
        let change = section(handoff, from: "private func changeMark(", to: "\n    }\n")
        let write = offset(of: "let failure = await Self.write(edit, to: library)", in: change)
        let remove = offset(of: "if covers { KeeperAutomation.removeConversationCardsNowPrivate() }", in: change)
        XCTAssertGreaterThan(write, 0)
        XCTAssertGreaterThan(remove, write)
        XCTAssertEqual(occurrences(of: "removeConversationCardsNowPrivate()", in: change), 1)
        XCTAssertEqual(occurrences(of: "removeConversationCardsNowPrivate()", in: handoff), 1)
    }

    /// The removal runs off the main actor, judges Keeper's own marks, and logs only a fixed message in the
    /// cards category: no card text, no error description.
    func testTheRemovalRunsDetachedAndLogsNoText() throws {
        let body = try removal()
        XCTAssertTrue(body.contains("Task.detached("))
        XCTAssertTrue(body.contains("let marks = privacy.marks"))
        XCTAssertLessThan(offset(of: "Task.detached(", in: body), offset(of: ".removeCards(nowPrivateUnder: marks)", in: body))
        XCTAssertEqual(occurrences(of: "removeCards(nowPrivateUnder:", in: body), 1)
        XCTAssertEqual(occurrences(of: "AILog.notice(", in: body), 1)
        XCTAssertEqual(occurrences(of: "AILog.notice(.cards, \"conversation cards could not drop Private text\"", in: body), 1)
        for forbidden in ["NSLog", "print(", "os_log", "Logger(", "localizedDescription", "\\("] {
            XCTAssertFalse(body.contains(forbidden), "The removal logs \(forbidden)")
        }
    }

    /// Marks that cannot judge (a day marked while the archive index is not current) would make the removal
    /// drop every card. As before a hand-off or a Shortcut, the index is refreshed first, inside the detached
    /// task, so every card goes only when the refresh cannot help (a locked iPhone, an archive that is not open).
    func testTheRemovalRefreshesThePrivacyIndexFirst() throws {
        let body = try removal()
        let refresh = offset(of: "if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }", in: body)
        XCTAssertGreaterThan(refresh, offset(of: "Task.detached(", in: body))
        XCTAssertLessThan(refresh, offset(of: ".removeCards(nowPrivateUnder: marks)", in: body))
    }

    // MARK: Phase 2b: Today's cards

    /// Today reads its cards through Keeper's stored marks (pending holds included), never asks for a charging
    /// run, and is handed the privacy revision and readability that make a card show time only while a mark
    /// is being changed or the marks cannot be read.
    func testTodayReadsCardsUnderKeepersMarksWithoutRequestingCharging() throws {
        let automation = try source("KeeperAutomation.swift")
        let loader = section(automation, from: "nonisolated static func todayCards(store: TranscriptStore)", to: "\n    }\n")
        XCTAssertTrue(loader.contains("let marks = privacy.marks"))
        XCTAssertTrue(loader.contains("ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: marks)"))
        XCTAssertTrue(loader.contains("return .unavailable"))
        // Review of PR #56: a stale privacy index is brought up to date before each read, through one refresh
        // shared by every day page (round 1, B6). Whether the marks could judge is reported by the read itself
        // (`cardsAndCacheState`, round 1, B3), not by a weaker check of Keeper's own.
        XCTAssertLessThan(offset(of: "if await marks.unavailable() != nil { await todayPrivacyRefresh.run() }", in: loader),
                          offset(of: "return ConversationCardReader(", in: loader))
        XCTAssertFalse(loader.contains("privacyKnown:"))
        XCTAssertFalse(loader.contains("requestCharging"))
        XCTAssertFalse(loader.contains("ConversationGenerator"))

        let tab = try source("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("cards: TodayCards(loader: KeeperAutomation.todayCards(store: store),"))
        XCTAssertTrue(tab.contains("privacyRevision: aiState.privacyRevision, privacyReadable: aiState.privacyReadable)"))
    }

    /// A mark request bumps the privacy revision right after the hold (or release) and before the write is
    /// queued, so cards read before it show time and duration only until they are read again.
    func testAMarkRequestBumpsThePrivacyRevisionAtOnce() throws {
        let handoff = try source("KeeperHandoff.swift")
        XCTAssertTrue(handoff.contains("var privacyReadable: Bool { marksLoaded && marksProblem == nil }"))
        let change = section(handoff, from: "private func changeMark(", to: "\n    }\n")
        let bump = offset(of: "privacyRevision += 1", in: change)
        XCTAssertGreaterThan(bump, offset(of: "services.pendingMarks.hold(hold, key: subject.key)", in: change))
        XCTAssertGreaterThan(bump, offset(of: "services.pendingMarks.release(key: subject.key)", in: change))
        XCTAssertLessThan(bump, offset(of: "lastMarkChange = Task {", in: change))
        let apply = section(handoff, from: "private func apply(_ loaded: Loaded, written: Int)", to: "\n    }\n")
        XCTAssertTrue(apply.contains("privacyRevision += 1"))
    }

    /// Review of PR #56: Today's two card reads (on a transcript change and the 30-second poll) both go through
    /// one function that shows a result only if no newer read started meanwhile.
    func testTodayShowsOnlyTheLatestCardRead() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let today = try String(contentsOf: ios.appendingPathComponent("PendantTranscripts/Sources/PendantTranscriptsUI/TodayView.swift"),
                               encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        let read = section(today, from: "private func readCards(_ loader: TodayCardsLoader, under revision: Int) async {", to: "\n    }\n")
        let started = offset(of: "let started = cardReads", in: read)
        XCTAssertGreaterThan(started, offset(of: "cardReads += 1", in: read))
        let guarded = offset(of: "guard !Task.isCancelled, started == cardReads else { return }", in: read)
        XCTAssertGreaterThan(guarded, offset(of: "let read = await loader.load(day)", in: read))
        XCTAssertLessThan(guarded, offset(of: "cardSource = read.source", in: read))
        XCTAssertEqual(occurrences(of: "cardSource = ", in: today), 2, "declared once and set only by readCards")
        XCTAssertEqual(occurrences(of: "cardSource = read.source", in: today), 1)
        XCTAssertEqual(occurrences(of: "await readCards(loader, under: revision)", in: today), 2)
        XCTAssertEqual(occurrences(of: "loader.load(", in: today), 1)
    }
}
