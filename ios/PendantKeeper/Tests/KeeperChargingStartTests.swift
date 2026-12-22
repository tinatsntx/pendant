import Foundation
@testable import PendantKeeper
import XCTest

/// Review round 4 of PR #41: which charging request is submitted, and with what earliest start.
@MainActor
final class KeeperChargingStartTests: XCTestCase, @unchecked Sendable {
    private struct CheckFailed: Error {}
    private enum Failure: Error { case work }

    func testBlockedRecentWakeWaitsAndNewAudioCanBringItForward() async {
        for unlocked in [true, false] {
            for busy in [true, false] {
                XCTAssertEqual(RecentWake.decision(fault: true, unlocked: unlocked, busy: busy), .pause)
                XCTAssertEqual(RecentWake.decision(fault: false, unlocked: unlocked, busy: busy),
                               unlocked && !busy ? .process : .retryLater)
            }
        }
        let now = Date()
        let retry = now.addingTimeInterval(RecentWake.delay)
        XCTAssertEqual(retry.timeIntervalSince(now), 900)
        XCTAssertTrue(KeeperChargingStart.submits(queued: true, queuedEarliest: retry, earliest: nil))
        XCTAssertFalse(KeeperChargingStart.submits(queued: true, queuedEarliest: nil, earliest: retry))
    }

    func testRecentPassesContinueAfterProgressAndYieldToIOSInBackground() async {
        let more = RecentSpeechPass(ready: true, progressed: true, expired: false, message: nil)
        XCTAssertTrue(more.requestWake)
        XCTAssertTrue(more.continueNow(active: true, retried: true))
        XCTAssertFalse(more.continueNow(active: false, retried: false))
        XCTAssertTrue(more.continueNow(active: false, continued: true, retried: true))
        let interrupted = RecentSpeechPass(ready: true, progressed: false, expired: true, message: nil)
        XCTAssertTrue(interrupted.requestWake)
        XCTAssertTrue(interrupted.continueNow(active: true, retried: false))
        XCTAssertFalse(interrupted.continueNow(active: true, retried: true))
        XCTAssertTrue(interrupted.continueNow(active: false, continued: true, retried: false))
        XCTAssertFalse(interrupted.continueNow(active: false, continued: true, retried: true))
        for stop in [RecentSpeechPass(ready: false, progressed: true, expired: false, message: nil),
                     RecentSpeechPass(ready: true, progressed: false, expired: false, message: nil)] {
            XCTAssertFalse(stop.requestWake)
            XCTAssertFalse(stop.continueNow(active: true, retried: false))
            XCTAssertFalse(stop.continueNow(active: false, continued: true, retried: false))
        }
    }

    func testAPlannedPauseOfALongerRunIsNotReportedToIOSAsAFailure() async {
        for pause in [SpeechRunEnd.Pause.sync, .locked, .archive, .remaining, .stopped] {
            XCTAssertTrue(SpeechRunEnd.paused(pause).success, "\(pause)")
            XCTAssertTrue(SpeechRunEnd.paused(pause).notice?.contains("Saved transcripts are kept.") == true, "\(pause)")
        }
        XCTAssertTrue(SpeechRunEnd.finished.success)
        XCTAssertNil(SpeechRunEnd.finished.notice)
        XCTAssertFalse(SpeechRunEnd.expired.success)
        XCTAssertFalse(SpeechRunEnd.failed.success)
        XCTAssertEqual(SpeechRunEnd.afterPass(drained: true, failed: false, saved: 3), .finished)
        XCTAssertEqual(SpeechRunEnd.afterPass(drained: false, failed: false, saved: 0), .paused(.remaining))
        XCTAssertEqual(SpeechRunEnd.afterPass(drained: false, failed: true, saved: 0), .failed)
        XCTAssertEqual(SpeechRunEnd.afterPass(drained: false, failed: true, saved: 3), .paused(.remaining))
        // A real error stays a failure, even on a locked phone. Only a lock explains an unreadable file.
        let denied = CocoaError(.fileReadNoPermission), damaged = CocoaError(.fileReadCorruptFile)
        XCTAssertEqual(SpeechRunEnd.interrupted(by: denied, deadline: false, unlocked: true), .failed)
        XCTAssertEqual(SpeechRunEnd.interrupted(by: denied, deadline: false, unlocked: false), .paused(.locked))
        XCTAssertEqual(SpeechRunEnd.interrupted(by: damaged, deadline: false, unlocked: false), .failed)
        XCTAssertEqual(SpeechRunEnd.interrupted(by: damaged, deadline: true, unlocked: true), .paused(.remaining))
        XCTAssertEqual(SpeechRunEnd.blocked(unlocked: false), .paused(.locked))
        XCTAssertEqual(SpeechRunEnd.blocked(unlocked: true), .paused(.archive))
    }

    func testLongerRunProgressMovesDuringAClipAndNeverGoesBack() async {
        var run = SpeechRunProgress(queued: 2)
        XCTAssertEqual(run.total, 300)
        run.recognizing(0.5)
        run.recognizing(0.2)
        XCTAssertEqual(run.completed, 50)
        run.recognizing(1)
        XCTAssertEqual(run.completed, 99, "a clip counts in full only once it ends")
        run.clipEnded(saved: true)
        run.remaining(1)
        XCTAssertEqual([run.saved, Int(run.completed), Int(run.total)], [1, 100, 300])
        run.recognizing(.nan)
        run.recognizing(0.4)
        XCTAssertEqual(run.completed, 140)
        // A failed clip is passed, not saved, so the next one still moves the run.
        run.clipEnded(saved: false)
        XCTAssertEqual([run.saved, Int(run.completed)], [1, 200])
        run.recognizing(0.1)
        XCTAssertEqual(run.completed, 210)
        run.clipEnded(saved: true)
        run.clipEnded(saved: true)
        XCTAssertGreaterThan(run.total, run.completed, "the total never falls behind")
    }

    func testOnlyTheClipInProgressCanEndOrCount() async {
        var clip = SpeechClipInProgress()
        let first = UUID(), second = UUID()
        clip.began(first)
        XCTAssertTrue(clip.ended(first))
        XCTAssertNil(clip.id, "a late callback finds no clip to count toward")
        clip.began(second)
        XCTAssertFalse(clip.ended(first))
        XCTAssertEqual(clip.id, second)
        clip.abandon()
        XCTAssertFalse(clip.ended(second))
    }

    func testOnlyALockExplainsAnUnreadableArchiveScan() async {
        let locked = CocoaError(.fileReadNoPermission)
        XCTAssertTrue(KeeperTranscriptionScan.explainedByLock(locked, locked: true, lockChanged: false))
        XCTAssertTrue(KeeperTranscriptionScan.explainedByLock(locked, locked: false, lockChanged: true))
        XCTAssertFalse(KeeperTranscriptionScan.explainedByLock(locked, locked: false, lockChanged: false))
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        XCTAssertTrue(KeeperTranscriptionScan.explainedByLock(posix, locked: true, lockChanged: false))
        XCTAssertFalse(KeeperTranscriptionScan.explainedByLock(CocoaError(.fileReadCorruptFile), locked: true, lockChanged: true))
    }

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
