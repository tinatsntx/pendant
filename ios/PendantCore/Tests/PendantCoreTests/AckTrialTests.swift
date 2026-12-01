import Foundation
import XCTest
@testable import PendantCore
#if PENDANT_SYNTHETIC_ACK && os(Linux)
import Glibc
#endif

final class AckTrialTests: XCTestCase {
    func testM3WindowRefusesMissingOrUnverifiedOlderPagesAndEvenVerifiedOutOfWindowPages() throws {
        let rig = try AckTrialRig { $0.index != 2_610_595 }
        let stored: ClosedRange<UInt32> = 2_610_595...2_610_611
        let window: ClosedRange<UInt32> = 2_610_599...2_610_611
        let before = try status(oldest: stored.lowerBound, newest: stored.upperBound, free: 47)
        try rig.capture(window)
        XCTAssertThrowsError(try rig.prepare(before, window, through: 2_610_610)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.missing(2_610_595)))
        }

        try rig.capture(2_610_595...2_610_598)
        XCTAssertThrowsError(try rig.prepare(before, window, through: 2_610_610)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.decodeUnverified(2_610_595)))
        }

        try rig.reopen()
        XCTAssertThrowsError(try rig.prepare(before, window, through: 2_610_610)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .windowMismatch)
        }
        XCTAssertEqual(try rig.archive.ackTrialState(), .none)
    }

    func testGapNeverProducesPartialPlanAndOutOfOrderReplayCanFillIt() throws {
        let rig = try AckTrialRig()
        let before = try status(oldest: 10, newest: 14, free: 59)
        try rig.capture(12...14)
        try rig.capture(10...10)
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.missing(11)))
        }
        try rig.capture(10...11)
        let plan = try rig.prepare(before, 10...14, through: 12)
        XCTAssertEqual(plan.intent.oldest, 10)
        XCTAssertEqual(plan.intent.upTo, 12)
        XCTAssertEqual(plan.intent.reclaimedPages, 3)
        XCTAssertEqual(rig.archive.entries.count, 5)
    }

    func testWrappedRangeNewEpochAndSessionMismatchFailClosed() throws {
        let rig = try AckTrialRig()
        let last = UInt32(Int32.max)
        try rig.capture(last...last)
        let wrapped = try status(oldest: last, newest: 1, free: 62)
        XCTAssertThrowsError(try rig.prepare(wrapped, 0...1, through: 0)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .invalidRange)
        }

        let earlierRange = try status(oldest: last - 1, newest: last, free: 62)
        try rig.capture((last - 1)...(last - 1))
        let nextEpoch = try PageScope(device: rig.scope.device, session: rig.scope.session, epoch: "next")
        XCTAssertThrowsError(try rig.archive.prepareAckTrial(before: rig.snapshot(earlierRange, scope: nextEpoch),
            syntheticWindow: (last - 1)...last, through: last - 1)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.missing(last - 1)))
        }
        let changedSession = try status(oldest: last - 1, newest: last, free: 62, session: 8)
        XCTAssertThrowsError(try rig.prepare(changedSession, (last - 1)...last, through: last - 1)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .scopeMismatch)
        }
    }

    func testPlanRefusesInconsistentCountersAndRechecksBackupAfterPreview() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let inconsistent = try status(oldest: 10, newest: 14, free: 60)
        XCTAssertThrowsError(try rig.prepare(inconsistent, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .inconsistentPageCount)
        }
        XCTAssertEqual(rig.archive.boundary(scope: rig.scope, oldest: 10, newest: 12).verifiedThrough, 12)
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 11 })
        try FileManager.default.removeItem(at: rig.backup.appendingPathComponent(entry.rawPath))
        let before = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(11)))
        }
    }

    func testRestartAfterIntentWithoutTransmissionBlocksReplay() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let before = try status(oldest: 10, newest: 14, free: 59)
        let plan = try rig.prepare(before, 10...14, through: 12)
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(plan.intent))
        XCTAssertThrowsError(try rig.confirm(before, pages: (UInt32(10)...14).map { synthetic($0) })) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .unexpectedObservation)
        }
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
        XCTAssertThrowsError(try rig.perform(plan, status: before) { _ in XCTFail("Restart must disable the write") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(plan.intent))
    }

    func testReconciliationNeedsMatchingStatusAndExactSuffix() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let before = try status(oldest: 10, newest: 14, free: 59)
        let plan = try rig.prepare(before, 10...14, through: 12)
        let expected = try status(oldest: 13, newest: 14, free: 62)
        let wrongFree = try status(oldest: 13, newest: 14, free: 61)
        let observations: [(StorageState, [UInt32])] = [
            (wrongFree, [13, 14]), (expected, [13]), (expected, [12, 13, 14]), (expected, [12, 14]), (expected, [13, 13]),
        ]
        for (after, delivered) in observations {
            XCTAssertThrowsError(try rig.confirm(after, pages: delivered.map { synthetic($0) })) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .unexpectedObservation)
            }
        }
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(plan.intent))
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 10 })
        try FileManager.default.removeItem(at: rig.backup.appendingPathComponent(entry.rawPath))
        XCTAssertThrowsError(try rig.confirm(expected, pages: [synthetic(13), synthetic(14)])) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(10)))
        }
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(plan.intent))
    }

    func testPrewriteRefusesNewlyReportedOlderPagesAndBurnsAuthorization() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let reviewed = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(reviewed, 10...14, through: 12)
        let actual = try status(oldest: 8, newest: 14, free: 57)
        XCTAssertThrowsError(try rig.perform(authorization, status: actual) { _ in XCTFail("Unsafe write") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .statusChanged)
        }
        XCTAssertThrowsError(try rig.perform(authorization, status: reviewed) { _ in XCTFail("Unexpected retry") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testPrewriteRefusesDifferentConnectionAndUncorrelatedStatus() throws {
        for mismatch in [AckPlanner.Refusal.statusChanged, .statusCorrelationMismatch] {
            let rig = try AckTrialRig()
            try rig.capture(10...14)
            let state = try status(oldest: 10, newest: 14, free: 59)
            let reviewed = rig.snapshot(state)
            let authorization = try rig.archive.prepareAckTrial(before: reviewed, syntheticWindow: 10...14, through: 12)
            XCTAssertThrowsError(try rig.archive.performAckTrialWrite(authorization, readStatus: { request in
                if mismatch == .statusChanged {
                    return rig.snapshot(state, connection: UUID(), request: request)
                }
                return reviewed
            }, write: { _ in XCTFail("Unexpected write") })) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, mismatch)
            }
        }
    }

    func testStaleStatusAndExpiredAuthorizationFailClosed() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let stale = rig.snapshot(state)
        rig.clock.now = rig.clock.now.advanced(by: .seconds(6))
        XCTAssertThrowsError(try rig.archive.prepareAckTrial(before: stale, syntheticWindow: 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .staleStatus)
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        rig.clock.now = rig.clock.now.advanced(by: .seconds(31))
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _ in XCTFail("Expired write") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationExpired)
        }
    }

    func testPrewriteRereadsBackupAndRejectsStatusThatAgesDuringVerification() throws {
        let clock = AckTrialClock()
        var advanceClock = false
        let rig = try AckTrialRig(clock: clock) { _ in
            if advanceClock { clock.now = clock.now.advanced(by: .seconds(6)) }
            return true
        }
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        advanceClock = true
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _ in XCTFail("Status became stale") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .staleStatus)
        }

        let missingCopy = try AckTrialRig()
        try missingCopy.capture(10...14)
        let beforeRemoval = try missingCopy.prepare(state, 10...14, through: 12)
        let entry = try XCTUnwrap(missingCopy.archive.entries.first { $0.index == 11 })
        try FileManager.default.removeItem(at: missingCopy.backup.appendingPathComponent(entry.rawPath))
        XCTAssertThrowsError(try missingCopy.perform(beforeRemoval, status: state) { _ in XCTFail("Backup disappeared") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(11)))
        }
    }

    func testAuthorizationIsSingleUseEvenWhenWriterThrows() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        var writes = 0
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { write in
            XCTAssertEqual(write.connectionID, rig.connection)
            XCTAssertEqual(write.boundary.upTo, 12)
            writes += 1
            throw CoreError.storageFailure
        }) { XCTAssertEqual($0 as? CoreError, .storageFailure) }
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _ in writes += 1 }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testAbandonmentKeepsOriginalJournalAndPermanentlyDisablesWrite() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let before = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(before, 10...14, through: 12)
        let pending = rig.root.appendingPathComponent("ledger/ack-trial.pending.json")
        let journal = try Data(contentsOf: pending)
        try rig.archive.abandonPendingAckTrial()
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .abandoned)
        XCTAssertThrowsError(try rig.perform(authorization, status: before) { _ in XCTFail("Abandoned write") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialState(), .abandoned(authorization.intent))
        XCTAssertEqual(try Data(contentsOf: pending), journal)
        XCTAssertEqual(try Data(contentsOf: rig.root.appendingPathComponent("ledger/ack-trial.abandoned.json")), journal)
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
        let after = try status(oldest: 13, newest: 14, free: 62)
        XCTAssertThrowsError(try rig.confirm(after, pages: [synthetic(13), synthetic(14)])) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .noPendingTrial)
        }
        XCTAssertEqual(rig.archive.entries.map(\.index).sorted(), [10, 11, 12, 13, 14])
    }

    func testReconciliationRejectsChangedSuffixBytesAndOldBatchAfterRestart() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...13)
        let before = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .missingSuffix(14))
        }
        try rig.capture(14...14)
        let authorization = try rig.prepare(before, 10...14, through: 12)
        try rig.reopen()
        let after = try status(oldest: 13, newest: 14, free: 62)
        let page13 = synthetic(13)
        let changed14 = synthetic(14, packet: Data([0xb8]) + Data(repeating: 30, count: 39))
        XCTAssertEqual(authorization.intent.proof?.suffixHashes, [13: SHA256.hex(page13), 14: SHA256.hex(synthetic(14))])
        XCTAssertThrowsError(try rig.confirm(after, pages: [page13, changed14])) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .unexpectedObservation)
        }
        XCTAssertThrowsError(try rig.confirm(after, pages: [page13, synthetic(14)], batchTime: rig.clock.now.advanced(by: .seconds(-1)))) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .unexpectedObservation)
        }
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(authorization.intent))
        try rig.confirm(after, pages: [synthetic(14), page13])
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .confirmed)
    }

    #if PENDANT_SYNTHETIC_ACK
    func testSyntheticAckMatchesPinnedGoldenBytes() throws {
        let rig = try AckTrialRig()
        let before = try status(oldest: 12_345, newest: 12_346, free: 62)
        try rig.capture(12_345...12_346)
        let plan = try rig.prepare(before, 12_345...12_346, through: 12_345)
        let vectors = try XCTUnwrap(fixture("encoders")["vectors"] as? [[String: Any]])
        let vector = try XCTUnwrap(vectors.first { $0["name"] as? String == "msg7_ack_12345" })
        try rig.perform(plan, status: before) { (write: consuming Archive.AckWrite) in
            let packet = try encodeSyntheticAck(write, messageIndex: 3, requestID: 4)
            XCTAssertEqual(packet, hex(try XCTUnwrap(vector["hex"] as? String)))
        }
    }

    func testSimulatedFlashReclaimsExactlyTheVerifiedPrefix() throws {
        let rig = try AckTrialRig()
        var flash = SimulatedFlash(indices: 10...14)
        let before = try flash.snapshot()
        try rig.capture(10...14)
        let plan = try rig.prepare(before, 10...14, through: 12)
        let suffix = flash.pages.filter { $0.key > plan.intent.upTo }
        try rig.perform(plan, status: before) { (write: consuming Archive.AckWrite) in
            try flash.apply(encodeSyntheticAck(write, messageIndex: 0, requestID: 1))
        }
        let after = try flash.snapshot()
        XCTAssertEqual(after.freePages - before.freePages, 3)
        XCTAssertEqual(after.oldest, 13)
        XCTAssertEqual(flash.pages, suffix)

        try rig.confirm(after, pages: Array(flash.pages.values))
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialState(), .confirmed(plan.intent))
        XCTAssertThrowsError(try rig.prepare(after, 13...14, through: 13)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
        for entry in rig.archive.entries {
            XCTAssertEqual(try Data(contentsOf: rig.root.appendingPathComponent(entry.rawPath)), synthetic(entry.index))
        }
    }

    #if os(Linux)
    func testSyntheticAckCrashChild() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PENDANT_M4_CRASH_DIR"], let stage = env["PENDANT_M4_CRASH_STAGE"] else {
            throw XCTSkip("Crash helper requires a directory and crash stage from its parent")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let files = LocalFiles(beforePublish: { target in
            if stage == "before-publication", target.lastPathComponent == "ack-trial.pending.json" {
                _ = kill(getpid(), SIGKILL)
            }
        })
        let rig = try AckTrialRig(directory: directory, local: files)
        var flash = SimulatedFlash(indices: 10...14)
        let before = try flash.snapshot()
        let plan = try rig.prepare(before, 10...14, through: 12)
        if stage == "after-simulated-reclamation" {
            try rig.perform(plan, status: before) { (write: consuming Archive.AckWrite) in
                try flash.apply(encodeSyntheticAck(write, messageIndex: 0, requestID: 1))
            }
            // Persist the independently simulated flash before the host commits its observation.
            try LocalFiles().writeOnce(JSONEncoder().encode(flash), to: directory.appendingPathComponent("simulated-flash.json"))
        } else if stage != "after-publication" {
            return XCTFail("Unexpected crash stage or missed pre-publication kill: \(stage)")
        }
        _ = kill(getpid(), SIGKILL)
        XCTFail("The crash injection did not terminate the process")
    }

    func testSIGKILLBeforeIntentPublicationLeavesNoLiveAuthorization() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        try killChild(rig, at: "before-publication")
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("simulated-flash.json").path))
        let recovered = try FileManager.default.contentsOfDirectory(at: rig.root.appendingPathComponent("recovery/pending"),
                                                                    includingPropertiesForKeys: nil)
        XCTAssertEqual(recovered.count, 1)
        let draft = try JSONDecoder().decode(AckPlanner.Intent.self, from: Data(contentsOf: XCTUnwrap(recovered.first)))
        XCTAssertEqual(draft.upTo, 12)
        _ = try rig.prepare(status(oldest: 10, newest: 14, free: 59), 10...14, through: 12)
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testSIGKILLAfterIntentPublicationBeforeWritePreservesPendingJournal() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        try killChild(rig, at: "after-publication")
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("simulated-flash.json").path))
        let before = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(before, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
    }

    func testSIGKILLAfterPersistingSimulatedReclamationLeavesPendingJournal() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        try killChild(rig, at: "after-simulated-reclamation")
        try rig.reopen()
        guard case .pending(let intent) = try rig.archive.ackTrialState() else { return XCTFail("Expected durable pending intent") }
        let bytes = try Data(contentsOf: rig.directory.appendingPathComponent("simulated-flash.json"))
        let flash = try JSONDecoder().decode(SimulatedFlash.self, from: bytes)
        let after = try flash.snapshot()
        XCTAssertEqual(Set(flash.pages.keys), [13, 14])
        XCTAssertThrowsError(try rig.prepare(after, 13...14, through: 13)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
        try rig.confirm(after, pages: Array(flash.pages.values))
        try rig.reopen()
        XCTAssertEqual(try rig.archive.ackTrialState(), .confirmed(intent))
        XCTAssertEqual(rig.archive.entries.map(\.index).sorted(), [10, 11, 12, 13, 14])
    }

    private func killChild(_ rig: AckTrialRig, at stage: String) throws {
        rig.archive.close()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["PendantCoreTests.AckTrialTests/testSyntheticAckCrashChild"]
        child.environment = ["PENDANT_M4_CRASH_DIR": rig.directory.path, "PENDANT_M4_CRASH_STAGE": stage]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
    }
    #endif
    #endif
}

private final class AckTrialClock {
    var now = ContinuousClock.Instant.now
}

private final class AckTrialRig {
    let directory: URL
    let root: URL
    let backup: URL
    let scope: PageScope
    let clock: AckTrialClock
    let connection = UUID()
    var archive: Archive
    private let ownsDirectory: Bool

    init(directory: URL? = nil, local: LocalFiles = LocalFiles(), clock: AckTrialClock = AckTrialClock(),
         decode: @escaping (LedgerEntry) -> Bool = { _ in true }) throws {
        self.directory = directory ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pendant-ack-trial-\(UUID().uuidString)")
        ownsDirectory = directory == nil
        root = self.directory.appendingPathComponent("primary")
        backup = self.directory.appendingPathComponent("backup")
        self.clock = clock
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        scope = try PageScope(device: "synthetic-device", session: 7, epoch: "synthetic-epoch")
        archive = try Archive(root: root, backupRoot: backup, local: local, ackNow: { clock.now },
                              decodeVerified: { entry, _ in decode(entry) })
    }

    deinit {
        archive.close()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func reopen() throws {
        archive.close()
        let clock = self.clock
        archive = try Archive(root: root, backupRoot: backup, ackNow: { clock.now }, decodeVerified: { _, _ in true })
    }

    func capture(_ indices: ClosedRange<UInt32>) throws {
        for index in indices {
            try archive.capture(storageBuffer: synthetic(index), scope: scope, index: index, day: "2026-11-20")
        }
    }

    func snapshot(_ state: StorageState, scope: PageScope? = nil, connection: UUID? = nil,
                  request: UUID = UUID()) -> AckPlanner.Status {
        .init(scope: scope ?? self.scope, state: state, connectionID: connection ?? self.connection,
              requestID: request, receivedAt: clock.now)
    }

    func prepare(_ before: StorageState, _ window: ClosedRange<UInt32>, through: UInt32) throws -> Archive.AckAuthorization {
        try archive.prepareAckTrial(before: snapshot(before), syntheticWindow: window, through: through)
    }

    func perform(_ authorization: Archive.AckAuthorization, status: StorageState,
                 write: (consuming Archive.AckWrite) throws -> Void) throws {
        try archive.performAckTrialWrite(authorization, readStatus: { snapshot(status, request: $0) }, write: write)
    }

    func confirm(_ after: StorageState, pages: [Data], batchTime: ContinuousClock.Instant? = nil) throws {
        try archive.confirmAckTrial(readStatus: { snapshot(after, request: $0) }, download: { connection, request in
            .init(connectionID: connection, requestID: request, startedAt: batchTime ?? clock.now, stoppedAt: clock.now,
                  pages: pages)
        })
    }
}

private func status(oldest: UInt32, newest: UInt32, free: UInt64, session: UInt32 = 7) throws -> StorageState {
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:94-100,124-133,291-297.
    let state = Wire.integer(1, UInt64(oldest)) + Wire.integer(2, UInt64(newest)) + Wire.integer(3, UInt64(session))
        + Wire.integer(4, free) + Wire.integer(5, 64)
    return try StorageState(payload: Wire.bytes(5, Wire.bytes(5, state)))
}

#if PENDANT_SYNTHETIC_ACK
private func encodeSyntheticAck(_ write: consuming Archive.AckWrite, messageIndex: UInt32, requestID: UInt64) throws -> Data {
    guard requestID > 0, requestID <= Int64.max else { throw CoreError.malformed }
    // Omi@fab07e226686d94f8ae506f5f83c64de947f53b6 app/ios/Runner/Limitless/LimitlessProtocol.swift:85-97,117-123.
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:72-74,161-171.
    let payload = Wire.bytes(7, Wire.integer(1, UInt64(write.boundary.upTo)))
        + Wire.bytes(30, Wire.integer(1, requestID) + Wire.integer(2, 0))
    return Wire.integer(1, UInt64(messageIndex)) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, payload)
}

private struct SimulatedFlash: Codable {
    private(set) var pages: [UInt32: Data]

    init(indices: ClosedRange<UInt32>) {
        pages = Dictionary(uniqueKeysWithValues: indices.map { ($0, synthetic($0)) })
    }

    func snapshot() throws -> StorageState {
        try status(oldest: XCTUnwrap(pages.keys.min()), newest: XCTUnwrap(pages.keys.max()), free: 64 - UInt64(pages.count))
    }

    mutating func apply(_ packet: Data) throws {
        // Inclusive reclamation from pendant-cli's pinned proto/server.proto:72-74,170.
        let payload = try Wire.fields(Fragment(packet: packet).payload)
        let command = try Wire.fields(XCTUnwrap(Wire.message(payload, 7)))
        let cutoff = try XCTUnwrap(UInt32(exactly: XCTUnwrap(Wire.unique(command, 1)?.value)))
        pages = pages.filter { $0.key > cutoff }
    }
}
#endif
