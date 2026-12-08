import Foundation
import PendantTodayListing
import XCTest

/// Review of PR #28 at 8409fc4: Today lists days that exist only because of AI notes. Such a day shows
/// just its AI notes. It never reads a transcript or a summary, so an orphaned summary file can't reach
/// the decoder (Codex P1), and a Private recording awaiting its first summary never shows its text
/// there (Codex P2). Synthetic data only.
final class TodayListingTests: XCTestCase {
    private func todayView() throws -> String {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent("PendantTranscripts/Sources/PendantTranscriptsUI/TodayView.swift"),
                          encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func keeperSource(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("App/" + name), encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func section(_ text: String, from start: String, to end: String) -> String {
        guard let lower = text.range(of: start) else { XCTFail("missing " + start); return "" }
        guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { XCTFail("missing " + end); return "" }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    /// A day listed only for its AI notes is `.notesOnly`, and that branch builds nothing that reads the
    /// store: no `DailySummaryView`, no `transcriptDay`, no `daySnapshot`.
    func testANotesOnlyDayNeverReadsTheStore() throws {
        XCTAssertEqual(TodayListing.content(for: "2026-12-01", qualifying: ["2026-11-30"], noteDays: ["2026-12-01"]), .notesOnly)
        XCTAssertEqual(TodayListing.content(for: "2026-12-01", qualifying: [], noteDays: ["2026-12-01"]), .notesOnly)
        // A day in neither set reads nothing either.
        XCTAssertEqual(TodayListing.content(for: "2026-12-02", qualifying: [], noteDays: []), .notesOnly)
        let today = try todayView()
        let destination = section(today, from: ".navigationDestination(for: DaySelection.self) { selection in", to: ".searchable(")
        let notesOnly = section(destination, from: "case .notesOnly:", to: "\n            }\n")
        XCTAssertTrue(notesOnly.contains("List { notesOnlyDay(selection.day) }"))
        for word in ["store", "DailySummaryView", "transcriptDay", "daySnapshot", "dayAccessory", "passage"] {
            XCTAssertFalse(notesOnly.contains(word), "the notes-only branch mentions " + word)
        }
        let full = section(destination, from: "case .full:", to: "case .notesOnly:")
        XCTAssertTrue(full.contains("DailySummaryView(day: selection.day, store: store,"))
        // The day's content is decided by `TodayListing` from the same reload that listed it.
        XCTAssertTrue(today.contains("content: TodayListing.content(for: day, qualifying: qualifying, noteDays: noteDays)"))
        XCTAssertTrue(today.contains("qualifying = Set(noted)\n"))
        XCTAssertEqual(today.components(separatedBy: "DailySummaryView(day: selection.day").count - 1, 1)
        XCTAssertEqual(today.components(separatedBy: "store.transcriptDay(").count - 1, 1)
    }

    /// A day with an indexed summary stays `main`'s full day, notes or not. So does a day `main`'s
    /// search returned.
    func testADayWithASummaryAndNotesStaysFull() {
        XCTAssertEqual(TodayListing.content(for: "2026-12-01", qualifying: ["2026-12-01"], noteDays: ["2026-12-01"]), .full)
        XCTAssertEqual(TodayListing.content(for: "2026-12-01", qualifying: ["2026-12-01"], noteDays: []), .full)
        // During a search, a day whose summary did not match but whose notes did shows only the notes.
        XCTAssertEqual(TodayListing.content(for: "2026-11-30", qualifying: ["2026-12-01"], noteDays: ["2026-11-30"]), .notesOnly)
        XCTAssertEqual(TodayListing.days(qualifying: ["2026-11-29", "2026-12-01"], noteDays: ["2026-12-01", "2026-11-30"]),
                       ["2026-12-01", "2026-11-30", "2026-11-29"])
    }

    /// A manually transcribed Private recording awaiting its first summary has no indexed summary, so
    /// `main` lists no row for its day. An AI note on that day lists it as `.notesOnly`, and Keeper then
    /// shows only the AI notes: no passages, no Private switch, no Ask actions.
    func testANotesOnlyDayWithAnUnsummarizedPrivateRecordingShowsNoPassageText() throws {
        let summarized: Set<String> = ["2026-11-30"]
        XCTAssertEqual(TodayListing.content(for: "2026-12-01", qualifying: summarized, noteDays: ["2026-12-01"]), .notesOnly)
        let tab = try keeperSource("RecordingsTab.swift")
        let notesOnly = section(tab, from: "notesOnlyDay: { day in", to: "})")
        XCTAssertTrue(notesOnly.contains("AINotesSection(day: day)"))
        for word in ["KeeperDayAccessory", "PrivateMarkSection", "AskAppsSection", "transcripts", "store"] {
            XCTAssertFalse(notesOnly.contains(word), "Keeper's notes-only day mentions " + word)
        }
        let views = try keeperSource("HandoffViews.swift")
        let notes = section(views, from: "struct AINotesSection: View {", to: "\n}\n")
        for word in ["transcript", "Transcript", "store", "passage"] {
            XCTAssertFalse(notes.contains(word), "AINotesSection mentions " + word)
        }
    }

    /// Gemini's Lows at 8409fc4: AI settings reads no Shortcuts setting while Shortcuts are off, and only
    /// Today's tab reloads the shared AI state on each resume.
    func testShortcutsSettingIsNotReadAndAIStateReloadsOnce() throws {
        let settings = try keeperSource("AISettingsView.swift")
        let gate = section(settings, from: "if KeeperFeatures.shortcuts {", to: "} else {")
        XCTAssertTrue(gate.contains("try library.loadShortcutSettings()"))
        XCTAssertEqual(settings.components(separatedBy: "loadShortcutSettings(").count - 1, 1)
        let tab = try keeperSource("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("if phase == .active, section == .today { aiState.reload() }\n"))
        XCTAssertEqual(tab.components(separatedBy: "aiState.reload()").count - 1, 1)
    }
}
