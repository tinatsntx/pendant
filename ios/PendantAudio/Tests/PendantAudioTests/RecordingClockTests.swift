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
