import Foundation
import XCTest
@testable import PendantAudio

final class RecordingClockTests: XCTestCase {
    func testGapCrossingMidnightUsesNextPageAtExactJoin() throws {
        let midnight = Date(timeIntervalSinceReferenceDate: 86_400)
        var clock = RecordingClock(packetsPerSecond: 50)
        clock.append(pageStart: midnight.addingTimeInterval(-1), packets: 0..<35)
        clock.append(pageStart: midnight.addingTimeInterval(12), packets: 0..<4)

        XCTAssertEqual(clock.start, midnight.addingTimeInterval(-1))
        XCTAssertEqual(clock.duration, 0.78)
        XCTAssertEqual(clock.date(at: 0), clock.start)
        XCTAssertEqual(try XCTUnwrap(clock.date(at: 0.69)).timeIntervalSince(midnight), -0.31, accuracy: 1e-8)
        XCTAssertEqual(clock.date(at: 0.7), midnight.addingTimeInterval(12))
        XCTAssertEqual(try XCTUnwrap(clock.date(at: 0.78)).timeIntervalSince(midnight), 12.08, accuracy: 1e-8)
    }

    /// The span runs to the last page's end, 12.08 s after midnight, not to start + duration, which
    /// would end 0.22 s before midnight (Keeper's Private days are judged against it).
    func testWallClockSpanIncludesTheGapAcrossMidnight() throws {
        let midnight = Date(timeIntervalSinceReferenceDate: 86_400)
        var clock = RecordingClock(packetsPerSecond: 50)
        XCTAssertNil(clock.wallClockSpan)
        clock.append(pageStart: midnight.addingTimeInterval(-1), packets: 0..<35)
        clock.append(pageStart: midnight.addingTimeInterval(12), packets: 0..<4)
        let span = try XCTUnwrap(clock.wallClockSpan)
        XCTAssertEqual(span.start, midnight.addingTimeInterval(-1))
        XCTAssertEqual(span.end.timeIntervalSince(midnight), 12.08, accuracy: 1e-8)
        XCTAssertLessThan(clock.start.addingTimeInterval(clock.duration), midnight)
    }

    /// Each slice's span runs from its own page start for its own length, so Keeper can place any run
    /// of pages in time (`Recording.pageSpans`).
    func testSliceSpansFollowEachPage() throws {
        let midnight = Date(timeIntervalSinceReferenceDate: 86_400)
        var clock = RecordingClock(packetsPerSecond: 50)
        XCTAssertTrue(clock.sliceSpans.isEmpty)
        clock.append(pageStart: midnight.addingTimeInterval(-1), packets: 0..<35)
        clock.append(pageStart: midnight.addingTimeInterval(12), packets: 0..<4)
        let spans = clock.sliceSpans
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].start, midnight.addingTimeInterval(-1))
        XCTAssertEqual(spans[0].duration, 0.7, accuracy: 1e-8)
        XCTAssertEqual(spans[1].start, midnight.addingTimeInterval(12))
        XCTAssertEqual(spans[1].duration, 0.08, accuracy: 1e-8)
    }

    func testWallClockSpanWhenTheClockStepsBack() throws {
        let base = Date(timeIntervalSinceReferenceDate: 0)
        var clock = RecordingClock(packetsPerSecond: 50)
        clock.append(pageStart: base, packets: 0..<500)                       // 10 s
        clock.append(pageStart: base.addingTimeInterval(-60), packets: 0..<50) // 1 s, after the clock stepped back a minute
        let span = try XCTUnwrap(clock.wallClockSpan)
        XCTAssertEqual(span.start, base.addingTimeInterval(-60))
        XCTAssertEqual(span.end, base.addingTimeInterval(10))
    }

    func testSliceBeginningMidPageAndInvalidOffsets() {
        let page = Date(timeIntervalSinceReferenceDate: 0)
        var clock = RecordingClock(packetsPerSecond: 50)
        XCTAssertNil(clock.date(at: 0))
        clock.append(pageStart: page, packets: 7..<10)
        XCTAssertEqual(clock.date(at: 0), page.addingTimeInterval(0.14))
        XCTAssertEqual(clock.date(at: 0.06), page.addingTimeInterval(0.20))
        for offset: Double in [-1, 0.061, .nan, -.infinity, .infinity] {
            XCTAssertNil(clock.date(at: offset))
        }
    }
}
