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
        let remove = offset(of: "if value { KeeperAutomation.removeConversationCardsNowPrivate() }", in: change)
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
}
