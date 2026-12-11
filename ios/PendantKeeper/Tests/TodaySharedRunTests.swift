import Foundation
import PendantTodayListing
import XCTest

/// Review round 2 of PR #56 (S1): Today's shared privacy-index refresh (`TodaySharedRun`) must stop when nobody
/// waits for it any more (Today left the foreground), keep going while someone still does, and never make a later
/// read wait on a run everyone gave up on.
final class TodaySharedRunTests: XCTestCase {
    /// S1 (a): the only caller is cancelled, so the work sees the cancellation (the archive scan stops).
    func testTheOnlyWaiterCancelledCancelsTheWork() async {
        let probe = RunProbe()
        let shared = TodaySharedRun {
            _ = await probe.start()
            if await waitForCancellation(seconds: 3) { await probe.cancelled() } else { await probe.finished() }
        }
        let caller = Task { await shared.run() }
        await until { await probe.starts == 1 }
        caller.cancel()
        await caller.value
        let cancels = await probe.cancels, finishes = await probe.finishes
        XCTAssertEqual(cancels, 1, "the work never saw its only caller leave")
        XCTAssertEqual(finishes, 0)
    }

    /// S1 (b): one of two callers is cancelled; the other still wants the result, so the work goes on to the end
    /// and the other caller gets it.
    func testOneOfTwoWaitersCancelledLeavesTheWorkRunning() async {
        let probe = RunProbe()
        let shared = TodaySharedRun {
            _ = await probe.start()
            if await waitForCancellation(seconds: 0.5) { await probe.cancelled() } else { await probe.finished() }
        }
        let leaving = Task { await shared.run() }
        let staying = Task { await shared.run() }
        await until { await probe.starts == 1 }
        try? await Task.sleep(nanoseconds: 200_000_000)  // both callers have joined the run
        leaving.cancel()
        await staying.value
        let starts = await probe.starts, cancels = await probe.cancels, finishes = await probe.finishes
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(cancels, 0, "the run was cancelled under a caller still waiting for it")
        XCTAssertEqual(finishes, 1)
        await leaving.value
    }

    /// S1 (c): a call after every caller gave up starts a fresh run at once, rather than joining the abandoned
    /// one (here one that does not stop at once, as a scan between its checks).
    func testARunAfterACancelledOneStartsFresh() async {
        let probe = RunProbe()
        let gate = RunGate()
        let shared = TodaySharedRun {
            let number = await probe.start()
            if number == 1 { await gate.wait() }
            await probe.finished()
        }
        let first = Task { await shared.run() }
        await until { await probe.starts == 1 }
        first.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)  // the caller's leaving reaches the shared run
        let second = Task { await shared.run() }
        await until(seconds: 2) { await probe.starts == 2 }
        let starts = await probe.starts
        XCTAssertEqual(starts, 2, "the call after a cancelled run joined the abandoned run")
        await gate.open()
        await second.value
        await first.value
    }
}

/// Counts a shared run's starts and how each ended.
private actor RunProbe {
    private(set) var starts = 0
    private(set) var cancels = 0
    private(set) var finishes = 0
    func start() -> Int {
        starts += 1
        return starts
    }
    func cancelled() { cancels += 1 }
    func finished() { finishes += 1 }
}

/// Holds a run until the test opens it, whatever cancellation says (as work between its cancellation checks).
private actor RunGate {
    private var opened = false
    func open() { opened = true }
    func wait() async {
        let deadline = Date().addingTimeInterval(10)
        while !opened && Date() < deadline {
            await Task.detached { try? await Task.sleep(nanoseconds: 10_000_000) }.value
        }
    }
}

/// Waits up to `seconds` for the current task to be cancelled; true if it was.
private func waitForCancellation(seconds: Double) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if Task.isCancelled { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return Task.isCancelled
}

/// Waits until `condition` holds, or `seconds` pass.
private func until(seconds: Double = 5, _ condition: () async -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while !(await condition()), Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}
