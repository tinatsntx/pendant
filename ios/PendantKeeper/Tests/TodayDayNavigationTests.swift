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

    private func section(_ text: String, from start: String, to end: String) -> String {
        guard let lower = text.range(of: start),
              let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { return "" }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    // MARK: Review round 3 repros

    /// Bug 1: inside the pager, a day's summary must not set a navigation title of its own; prefetched neighbour
    /// pages would otherwise set the bar's title to another day.
    func testPagerDaysSetNoTitleOfTheirOwn() throws {
        let today = try todayView()
        let content = section(today, from: "@ViewBuilder private func dayContent(_ day: String, _ status: TodayDayStatus) -> some View {",
                              to: "\n    }\n")
        let full = section(content, from: "case .listed(.full):", to: "case .listed(.notesOnly):")
        XCTAssertTrue(full.contains(".withoutNavigationTitle()"), "the pager's page hides the summary's own title")
        let summary = section(today, from: "public struct DailySummaryView<Accessory: View>: View {", to: "\n}\n")
        XCTAssertFalse(summary.isEmpty)
        XCTAssertFalse(summary.contains("        .navigationTitle(day)\n"), "no unconditional title")
        XCTAssertTrue(summary.contains("var showsNavigationTitle = true"), "standalone callers keep the title")
        // The pager sets the one title, from its selected day.
        let pager = section(today, from: "private struct TodayDayPager<Content: View>: View {", to: "\n}\n")
        XCTAssertTrue(pager.contains(".navigationTitle(day)"))
    }

    /// Bug 5: the pager keeps its page list in state, built outside `body`; `body` builds no list, sorts nothing
    /// and finds the selected page without a search.
    func testThePagerKeepsItsPagesOutOfBody() throws {
        let today = try todayView()
        let pager = section(today, from: "private struct TodayDayPager<Content: View>: View {", to: "\n}\n")
        XCTAssertFalse(pager.isEmpty)
        XCTAssertFalse(pager.contains("private var pages: [String] {"), "no page list computed on every read")
        XCTAssertTrue(pager.contains("@State private var pages: TodayDayPages?"))
        let body = section(pager, from: "    var body: some View {", to: "\n    }\n")
        XCTAssertFalse(body.isEmpty)
        for built in ["TodayDayNavigation.pages(", "TodayDayPages(", "listedDays", "firstIndex(of:"] {
            XCTAssertFalse(body.contains(built), "body evaluates " + built)
        }
        XCTAssertFalse(pager.contains("listedDays"), "no sort of every listed day")
    }

    /// Bug 6: the window is rebuilt around the selected day (not the opened one) when it goes stale, including
    /// at midnight.
    func testThePagerWindowIsAnchoredOnTheSelectedDay() throws {
        let today = try todayView()
        let pager = section(today, from: "private struct TodayDayPager<Content: View>: View {", to: "\n}\n")
        XCTAssertTrue(pager.contains("TodayDayPages(around: day, earliest: calendar.earliestDay, today: todayName)"))
        XCTAssertTrue(pager.contains("pages.isStale(selected: day, earliest: calendar.earliestDay, today: todayName)"))
        XCTAssertFalse(pager.contains("TodayDayNavigation.pages(opened: opened,"), "anchored on the opened day")
    }

    /// #48 item 3: the pager's minute check restarts when the calendar's earliest day or the app's activity changes
    /// (so it never refreshes against a stale calendar), stops in the background, does nothing once cancelled, and an
    /// earlier listed day is picked up at once.
    func testThePagerMinuteCheckFollowsTheCalendarAndTheForeground() throws {
        let today = try todayView()
        let pager = section(today, from: "private struct TodayDayPager<Content: View>: View {", to: "\n}\n")
        XCTAssertFalse(pager.isEmpty)
        XCTAssertTrue(pager.contains(".task(id: MinuteCheck(earliest: calendar.earliestDay, active: scenePhase == .active)) {"),
                      "keyed on the live calendar and the foreground")
        let task = section(pager, from: ".task(id: MinuteCheck(", to: "\n            }\n")
        XCTAssertTrue(task.contains("guard scenePhase == .active else { return }"), "paused in the background")
        XCTAssertTrue(task.contains("try? await Task.sleep(for: .seconds(60))\n                    guard !Task.isCancelled else { return }\n                    refreshPages()"),
                      "nothing after cancellation")
        XCTAssertTrue(pager.contains(".onChange(of: calendar.earliestDay) { refreshPages() }"))
        XCTAssertFalse(pager.contains("            .task {\n"), "no unkeyed task")
    }

    /// Bug 6 (the hazard, pure): with more days than the window holds, a window anchored on the opened day can lose
    /// the selected day when midnight passes; one anchored on the selected day keeps it.
    func testAWindowAnchoredOnTheOpenedDayCanLoseTheSelectedDayAtMidnight() {
        let opened = "2026-12-10"
        let window = TodayDayNavigation.pages(opened: opened, earliest: "2020-01-01", today: opened, limit: 30)
        let selected = window[0]  // swiped back to the window's first day
        XCTAssertEqual(selected, "2026-11-11")
        let afterMidnight = "2026-12-11"
        XCTAssertFalse(TodayDayNavigation.pages(opened: opened, earliest: "2020-01-01", today: afterMidnight, limit: 30)
            .contains(selected))
        XCTAssertTrue(TodayDayNavigation.pages(opened: selected, earliest: "2020-01-01", today: afterMidnight, limit: 30)
            .contains(selected))
    }

    /// The pager's stored window: consecutive pages, arithmetic positions, and rebuilt only when stale.
    func testDayPagesFindDaysByArithmeticAndGoStaleOnlyWhenNeeded() {
        let window = TodayDayPages(around: "2026-12-05", earliest: "2026-12-01", today: "2026-12-10")
        XCTAssertEqual(window.days.count, 10)
        for (offset, day) in window.days.enumerated() { XCTAssertEqual(window.index(of: day), offset) }
        XCTAssertNil(window.index(of: "2026-11-30"))
        XCTAssertNil(window.index(of: "2026-12-11"))
        XCTAssertNil(window.index(of: "garbage"))
        // Fresh for any page while nothing changes.
        for day in window.days { XCTAssertFalse(window.isStale(selected: day, earliest: "2026-12-01", today: "2026-12-10")) }
        // Midnight adds a day; an older listed day appears; a day outside the window is selected.
        XCTAssertTrue(window.isStale(selected: "2026-12-05", earliest: "2026-12-01", today: "2026-12-11"))
        XCTAssertTrue(window.isStale(selected: "2026-12-05", earliest: "2026-11-20", today: "2026-12-10"))
        XCTAssertTrue(window.isStale(selected: "2026-11-30", earliest: "2026-12-01", today: "2026-12-10"))
        // A full window moves only once the selected day reaches the edge that has more days past it.
        let full = TodayDayPages(around: "2026-12-10", earliest: "2020-01-01", today: "2026-12-10", limit: 30)
        XCTAssertEqual(full.days.count, 30)
        XCTAssertFalse(full.isStale(selected: "2026-12-01", earliest: "2020-01-01", today: "2026-12-11"))
        XCTAssertTrue(full.isStale(selected: "2026-12-10", earliest: "2020-01-01", today: "2026-12-11"))
        XCTAssertTrue(full.isStale(selected: full.days[0], earliest: "2020-01-01", today: "2026-12-10"))
        XCTAssertFalse(full.isStale(selected: full.days[1], earliest: "2020-01-01", today: "2026-12-10"))
        // Bug 6: rebuilt around the selected day, the selected day stays a page across midnight.
        let selected = full.days[0]
        let rebuilt = TodayDayPages(around: selected, earliest: "2020-01-01", today: "2026-12-11", limit: 30)
        XCTAssertNotNil(rebuilt.index(of: selected))
        XCTAssertFalse(rebuilt.isStale(selected: rebuilt.days[1], earliest: "2020-01-01", today: "2026-12-11"))
        // The earliest listed day, without sorting.
        let calendar = TodayCalendar(qualifying: ["2026-12-08", "2026-12-03"], noteDays: ["2026-12-05", "2026-11-29"])
        XCTAssertEqual(calendar.earliestDay, calendar.listedDays.first)
        XCTAssertEqual(calendar.earliestDay, "2026-11-29")
        XCTAssertNil(TodayCalendar().earliestDay)
    }

    /// Bug 5 benchmark (CI-runner or container numbers, debug build as `swift test` builds it; not a device). The
    /// pure work the pager does per `body` evaluation, on a synthetic 1,100-day calendar: 826a01b built the whole
    /// page list (sorting every listed day for the earliest) and searched it; now `body` reads the stored window and
    /// finds the page by arithmetic. A rebuild (on appear, at a window edge, or at midnight) is timed separately.
    /// SwiftUI's own rendering and diffing of the `TabView` pages is not measured here.
    func testBenchmarkPagerPageListPerBodyEvaluation() {
        var days: [String] = []
        var cursor = "2026-12-10"
        for _ in 0..<1_100 {
            days.append(cursor)
            cursor = TodayDayNavigation.shifted(cursor, by: -1) ?? cursor
        }
        days.reverse()
        let calendar = TodayCalendar(qualifying: Set(days.enumerated().filter { $0.offset % 3 != 0 }.map(\.element)),
                                     noteDays: Set(days.enumerated().filter { $0.offset % 3 == 0 }.map(\.element)))
        let today = days[days.count - 1], opened = days[550], selected = days[600]
        let window = TodayDayPages(around: selected, earliest: calendar.earliestDay, today: today)
        XCTAssertEqual(window.days, days, "the same 1,100 pages either way")
        let iterations = 100

        // 826a01b's `TodayDayPager.body`: `pages` (a computed list) and `firstIndex(of:)` on every evaluation.
        func before() -> Int {
            var sink = 0
            for _ in 0..<iterations {
                let all = TodayDayNavigation.pages(opened: opened, earliest: calendar.listedDays.first, today: today)
                sink &+= (all.firstIndex(of: selected) ?? -1) &+ all.count
            }
            return sink
        }
        // This commit's `body`: the stored window's days and the selected page's index.
        func after() -> Int {
            var sink = 0
            for _ in 0..<iterations { sink &+= (window.index(of: selected) ?? -1) &+ window.days.count }
            return sink
        }
        // This commit's rebuild, run only when the window is stale.
        func rebuild() -> Int {
            var sink = 0
            for _ in 0..<iterations {
                let pages = TodayDayPages(around: selected, earliest: calendar.earliestDay, today: today)
                sink &+= (pages.index(of: selected) ?? -1) &+ pages.days.count
            }
            return sink
        }
        func microseconds(_ work: () -> Int, expect: Int) -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            let sink = work()
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertEqual(sink, expect, "the timed work ran")
            return elapsed * 1_000_000 / Double(iterations)
        }
        let expected = iterations * (600 + 1_100)
        var runs: (before: [Double], after: [Double], rebuild: [Double]) = ([], [], [])
        for _ in 0..<7 {  // interleaved A/B/C
            runs.before.append(microseconds(before, expect: expected))
            runs.after.append(microseconds(after, expect: expected))
            runs.rebuild.append(microseconds(rebuild, expect: expected))
        }
        func summary(_ values: [Double]) -> String {
            let sorted = values.sorted()
            let fixed = { (v: Double) in String(format: "%.2f", v) }
            return "median \(fixed(sorted[sorted.count / 2])) µs, range \(fixed(sorted[0]))–\(fixed(sorted[sorted.count - 1])) µs, runs "
                + values.map(fixed).joined(separator: " ")
        }
        print("BENCH pager per body, 826a01b: " + summary(runs.before))
        print("BENCH pager per body, now: " + summary(runs.after))
        print("BENCH pager rebuild when stale, now: " + summary(runs.rebuild))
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
