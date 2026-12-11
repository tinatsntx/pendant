import Foundation
@testable import PendantKeeper
import XCTest

/// Review round 4 of PR #41: which charging request is submitted, and with what earliest start.
@MainActor
final class KeeperChargingStartTests: XCTestCase, @unchecked Sendable {
    private struct CheckFailed: Error {}
    private enum Failure: Error { case work }

    /// Item 4: a failed check never leaves an earlier check's spaced start on the retry request that
    /// `KeeperChargingRun.perform` submits after a work error.
    func testAFailedCheckNeverLeavesAnEarlierSpacedStart() async throws {
        let start = KeeperChargingStart()
        let now = Date()
        let later = now.addingTimeInterval(30 * 60)
        let needed = try await start.needsCharging { later }
        XCTAssertTrue(needed)
        XCTAssertEqual(start.earliest(now: now), later)

        var requested: [Date?] = []
        do {
            try await KeeperChargingRun.perform(work: { throw Failure.work },
                                                needsCharging: { try await start.needsCharging { throw CheckFailed() } },
                                                request: { requested.append(start.earliest(now: now)) })
            XCTFail("the work error is kept")
        } catch Failure.work {}
        XCTAssertEqual(requested, [nil])
        XCTAssertNil(start.earliest(now: now))
    }

    /// Item 3: submitting with the same identifier replaces the queued request, so a spaced retry gives
    /// way to a request that may start sooner (new servable work, or an earlier retry). A request the
    /// system may start at any time is never replaced, and neither is one that would start no later.
    func testASoonerRequestReplacesAQueuedSpacedOne() async {
        let now = Date()
        let later = now.addingTimeInterval(30 * 60)
        XCTAssertTrue(KeeperChargingStart.submits(queued: false, queuedEarliest: nil, earliest: nil))
        XCTAssertTrue(KeeperChargingStart.submits(queued: false, queuedEarliest: nil, earliest: later))
        XCTAssertFalse(KeeperChargingStart.submits(queued: true, queuedEarliest: nil, earliest: nil))
        XCTAssertFalse(KeeperChargingStart.submits(queued: true, queuedEarliest: nil, earliest: later))
        XCTAssertTrue(KeeperChargingStart.submits(queued: true, queuedEarliest: later, earliest: nil))
        XCTAssertTrue(KeeperChargingStart.submits(queued: true, queuedEarliest: later, earliest: now.addingTimeInterval(60)))
        XCTAssertFalse(KeeperChargingStart.submits(queued: true, queuedEarliest: later, earliest: later))
        XCTAssertFalse(KeeperChargingStart.submits(queued: true, queuedEarliest: later, earliest: later.addingTimeInterval(60)))
    }
}
