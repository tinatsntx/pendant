import XCTest
@testable import PendantKeeper

/// Review of PR #28 at 4c95201, Codex medium 2: a charging run refused because free space is below
/// what transcripts need asks for no further wake, whatever `needsCharging` says; any other work error
/// still asks for one as on `main`.
@MainActor
final class ChargingRunSpaceTests: XCTestCase, @unchecked Sendable {
    func testARunDeferredForSpaceAsksForNoWake() async throws {
        enum Failure: Error { case space, other }
        var requests = 0
        for _ in 0..<4 {
            do {
                try await KeeperChargingRun.perform(work: { throw Failure.space }, needsCharging: { true },
                                                    deferred: { ($0 as? Failure) == .space }, request: { requests += 1 })
                XCTFail("The refusal was lost")
            } catch Failure.space {}
        }
        XCTAssertEqual(requests, 0)
        do {
            try await KeeperChargingRun.perform(work: { throw Failure.other }, needsCharging: { true },
                                                deferred: { ($0 as? Failure) == .space }, request: { requests += 1 })
            XCTFail("The work failure was lost")
        } catch Failure.other {}
        XCTAssertEqual(requests, 1)
    }

    /// Gemini at 4c95201: "Retry after freeing space" reopens the archive without scheduling
    /// transcription, so the Sync tab asks once the disk-full fault clears while unlocked. Only that
    /// transition asks; staying full, staying clear, or clearing while locked never does.
    func testSpaceFreedReschedulesTranscriptionOnlyWhenTheFaultClearsUnlocked() async {
        XCTAssertTrue(KeeperSpaceRecovery.reschedules(wasFull: true, isFull: false, unlocked: true))
        XCTAssertFalse(KeeperSpaceRecovery.reschedules(wasFull: true, isFull: false, unlocked: false))
        XCTAssertFalse(KeeperSpaceRecovery.reschedules(wasFull: true, isFull: true, unlocked: true))
        XCTAssertFalse(KeeperSpaceRecovery.reschedules(wasFull: false, isFull: false, unlocked: true))
        XCTAssertFalse(KeeperSpaceRecovery.reschedules(wasFull: false, isFull: true, unlocked: true))
    }
}
