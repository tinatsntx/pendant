import Foundation
import PendantTodayListing
import XCTest

/// Today's date picker and day swipe (parity plan Phase 1). Pure day-name arithmetic and what a day reached that
/// way shows. Synthetic day names only.
final class TodayDayNavigationTests: XCTestCase {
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

    func testDayNamesParseAndFormatStrictly() {
        XCTAssertEqual(TodayDayNavigation.parse("2026-12-10").map { [$0.year, $0.month, $0.day] }, [2026, 12, 10])
        XCTAssertEqual(TodayDayNavigation.name(year: 2026, month: 3, day: 7), "2026-03-07")
        XCTAssertEqual(TodayDayNavigation.name(year: 24, month: 1, day: 1), "0024-01-01")
        for bad in ["", "2026-12", "2026-12-1", "26-12-10", "2026/12/10", "2026-13-01", "2026-00-10", "2026-02-30",
                    "2025-02-29", "2026-12-32", "0000-01-01", "２026-12-10", "2026-12-10 ", "+026-12-10", "2026--1-10"] {
            XCTAssertNil(TodayDayNavigation.parse(bad), bad)
        }
        XCTAssertNotNil(TodayDayNavigation.parse("2024-02-29"))
        XCTAssertNil(TodayDayNavigation.name(year: 2026, month: 2, day: 29))
    }

    func testShiftingMovesOneCalendarDayAcrossBoundaries() {
        XCTAssertEqual(TodayDayNavigation.shifted("2026-12-10", by: 1), "2026-12-11")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-12-10", by: -1), "2026-12-09")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-12-31", by: 1), "2027-01-01")
        XCTAssertEqual(TodayDayNavigation.shifted("2027-01-01", by: -1), "2026-12-31")
        XCTAssertEqual(TodayDayNavigation.shifted("2024-02-28", by: 1), "2024-02-29")
        XCTAssertEqual(TodayDayNavigation.shifted("2024-02-29", by: 1), "2024-03-01")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-02-28", by: 1), "2026-03-01")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-03-01", by: -1), "2026-02-28")
        XCTAssertEqual(TodayDayNavigation.shifted("2000-02-28", by: 1), "2000-02-29")
        XCTAssertEqual(TodayDayNavigation.shifted("1900-02-28", by: 1), "1900-03-01")
        // Clock changes don't exist for day names: a DST weekend is just two days.
        XCTAssertEqual(TodayDayNavigation.shifted("2026-03-08", by: 1), "2026-03-09")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-11-01", by: -1), "2026-10-31")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-12-10", by: 365), "2027-12-10")
        XCTAssertEqual(TodayDayNavigation.shifted("2026-12-10", by: 0), "2026-12-10")
        XCTAssertNil(TodayDayNavigation.shifted("not a day", by: 1))
        XCTAssertNil(TodayDayNavigation.shifted("9999-12-31", by: 1))
        XCTAssertNil(TodayDayNavigation.shifted("0001-01-01", by: -1))
        XCTAssertNil(TodayDayNavigation.shifted("2026-12-10", by: Int.max))
        // Every day of a leap year and back again.
        var day = "2023-12-31"
        for _ in 0..<366 { day = TodayDayNavigation.shifted(day, by: 1) ?? "" }
        XCTAssertEqual(day, "2024-12-31")
        for _ in 0..<366 { day = TodayDayNavigation.shifted(day, by: -1) ?? "" }
        XCTAssertEqual(day, "2023-12-31")
    }

    /// The pager's pages: one per calendar day from the earliest listed day to today, never past today, always
    /// including the opened day.
    func testPagesRunOneDayApartFromTheEarliestDayToToday() {
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-09", earliest: "2026-12-07", today: "2026-12-10"),
                       ["2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10"])
        // Across a month and a leap day.
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2024-03-01", earliest: "2024-02-28", today: "2024-03-01"),
                       ["2024-02-28", "2024-02-29", "2024-03-01"])
        // No listed days yet: the opened day up to today.
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-09", earliest: nil, today: "2026-12-10"),
                       ["2026-12-09", "2026-12-10"])
        // A day opened before the earliest listed day, or after "today" (a clock change), is still a page.
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-05", earliest: "2026-12-07", today: "2026-12-07"),
                       ["2026-12-05", "2026-12-06", "2026-12-07"])
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-11", earliest: "2026-12-10", today: "2026-12-10"),
                       ["2026-12-10", "2026-12-11"])
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-10", earliest: "garbage", today: "garbage"), ["2026-12-10"])
        XCTAssertEqual(TodayDayNavigation.pages(opened: "garbage", earliest: "2026-12-01", today: "2026-12-10"), [])
        // A long span keeps the days nearest the opened one, and the opened day.
        for opened in ["2020-01-01", "2023-06-15", "2026-12-10"] {
            let pages = TodayDayNavigation.pages(opened: opened, earliest: "2020-01-01", today: "2026-12-10", limit: 30)
            XCTAssertEqual(pages.count, 30)
            XCTAssertTrue(pages.contains(opened))
            XCTAssertEqual(pages, pages.sorted())
            for (earlier, later) in zip(pages, pages.dropFirst()) {
                XCTAssertEqual(TodayDayNavigation.shifted(earlier, by: 1), later)
            }
        }
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2020-01-01", earliest: "2020-01-01", today: "2026-12-10", limit: 30).first,
                       "2020-01-01")
        XCTAssertEqual(TodayDayNavigation.pages(opened: "2026-12-10", earliest: "2020-01-01", today: "2026-12-10", limit: 30).last,
                       "2026-12-10")
    }

    /// A day reached by the picker or a swipe: a listed day keeps `TodayListing`'s decision, and every other day
    /// says plainly whether it has transcribed recordings.
    func testAnUnlistedDaySaysWhetherItHasRecordings() {
        let calendar = TodayCalendar(qualifying: ["2026-12-08", "2026-12-10"], noteDays: ["2026-12-07", "2026-12-10"],
                                     awaitingSummary: ["2026-12-09"])
        XCTAssertEqual(calendar.status(for: "2026-12-10"), .listed(.full))
        XCTAssertEqual(calendar.status(for: "2026-12-08"), .listed(.full))
        XCTAssertEqual(calendar.status(for: "2026-12-07"), .listed(.notesOnly))
        XCTAssertEqual(calendar.status(for: "2026-12-09"), .awaitingNote)
        XCTAssertEqual(calendar.status(for: "2026-12-06"), .noRecordings)
        XCTAssertEqual(TodayCalendar().status(for: "2026-12-06"), .noRecordings)
        XCTAssertEqual(calendar.listedDays, ["2026-12-07", "2026-12-08", "2026-12-10"])
        // A notes-only day stays notes-only even if it also awaits a summary: nothing else is read for it.
        let notes = TodayCalendar(noteDays: ["2026-12-09"], awaitingSummary: ["2026-12-09"])
        XCTAssertEqual(notes.status(for: "2026-12-09"), .listed(.notesOnly))
    }

    /// The picker opens a day directly (a pushed page, not a scroll), and every page moves by swipe or button.
    func testPickerJumpsDirectlyAndPagesSwipe() throws {
        let today = try todayView()
        XCTAssertTrue(today.contains(".navigationDestination(item: $pickedDay) { selection in"))
        XCTAssertTrue(today.contains("TodayDayPager(opened: selection.day, listed: nil, calendar: calendar, zone: zone)"))
        // With a host path, the picked day goes onto it (review round 2, item 7).
        XCTAssertTrue(today.contains("if let openDay { openDay(selection) } else { pickedDay = selection }"))
        XCTAssertTrue(try keeperSource("RecordingsTab.swift").contains("openDay: { path.append($0) }"))
        XCTAssertFalse(today.contains("ScrollViewReader"), "the picker opens the day; it doesn't scroll to it")
        // The swipe is the system's page view (arbitrated with the back gesture and row actions), not a custom drag.
        XCTAssertTrue(today.contains(".tabViewStyle(.page(indexDisplayMode: .never))"))
        XCTAssertFalse(today.contains("DragGesture"))
        // The picker's days use the store's zone and the Gregorian calendar, like the day names.
        XCTAssertTrue(today.contains(".environment(\\.calendar, Self.gregorian(zone))"))
        XCTAssertTrue(today.contains("_date = State(initialValue: min(newest, now))"))
        XCTAssertTrue(today.contains("Label(\"Previous Day\", systemImage: \"chevron.left\")"))
        XCTAssertTrue(today.contains("Label(\"Next Day\", systemImage: \"chevron.right\")"))
        XCTAssertTrue(today.contains("DatePicker(\"Day\", selection: $date, in: ...Date(), displayedComponents: .date)"))
        // Plain words for a day without recordings, in the page and in the picker.
        XCTAssertTrue(today.contains("ContentUnavailableView(\"No Recordings\""))
        XCTAssertTrue(today.contains("Label(\"No recordings on this day\""))
        // Pull-to-sync is offered only when the host gives a sync.
        XCTAssertTrue(today.contains(".modifier(PullToSync(action: pullToSync))"))
        XCTAssertTrue(today.contains("content.refreshable { await action() }"))
    }
}
