import Foundation
import XCTest
@testable import PendantCore
#if PENDANT_SYNTHETIC_ACK && os(Linux)
import Glibc
#endif

final class AckTrialTests: XCTestCase {
    func testMissingTrialReceiptRefusesOtherwiseCompletePrefix() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .receiptUnavailable)
        }
    }

    func testSameVolumeCopyCannotBackAnAck() throws {
        let rig = try AckTrialRig(separateVolume: false)
        try rig.capture(10...14)
        let receipt = try XCTUnwrap(rig.readReceipt(10...12))
        XCTAssertEqual(try Archive.localVolumeIdentity(rig.root), try Archive.localVolumeIdentity(rig.backup))
        XCTAssertThrowsError(try rig.archive.importReceipt(receipt)) {
            XCTAssertEqual($0 as? CoreError, .malformed)
        }
        // Older imports can record read-back, but cannot satisfy the trial gate.
        let legacy = ExportReceipt(version: 2, scope: receipt.scope, firstIndex: receipt.firstIndex,
                                   lastIndex: receipt.lastIndex, rangeHash: receipt.rangeHash,
                                   destination: receipt.destination)
        try rig.archive.importReceipt(legacy)
        let state = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .receiptUnavailable)
        }
    }

    func testReceiptMustIdentifySeparateDestinationAndMatchFullLiveChallenge() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let localVolume = try rig.volumeIdentity(rig.root)
        let sameVolume = try XCTUnwrap(rig.readReceipt(10...12, pcVolume: localVolume))
        XCTAssertThrowsError(try rig.archive.importReceipt(sameVolume))
        let samePath = try XCTUnwrap(rig.readReceipt(10...12, pcPath: rig.root.path))
        XCTAssertThrowsError(try rig.archive.importReceipt(samePath))

        let partial = try XCTUnwrap(rig.readReceipt(10...11))
        try rig.archive.importReceipt(partial)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false))
        let full = try XCTUnwrap(rig.readReceipt(10...12))
        XCTAssertThrowsError(try rig.archive.importReceipt(partial))
        rig.clock.now = rig.clock.now.advanced(by: .seconds(301))
        XCTAssertThrowsError(try rig.archive.importReceipt(full))
        try rig.reopen()
        XCTAssertThrowsError(try rig.archive.importReceipt(full))
        let fresh = try XCTUnwrap(rig.readReceipt(10...12))
        try rig.archive.importReceipt(fresh)
        _ = try rig.prepare(state, 10...14, through: 12, importReceipt: false)
    }

    func testPCOnlyReceiptMayShareRawPOSIXDeviceNumberWithPhoneButVisibleCopyMayNot() throws {
        let rig = try AckTrialRig(mounted: false)
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        // A Mac's st_dev is only meaningful on that Mac, so it can equal the phone's own number.
        let phoneVolume = try rig.volumeIdentity(rig.root)
        XCTAssertTrue(phoneVolume.hasPrefix("posix:"))
        // The phone can see this copy, so the same identity is still a same-volume copy.
        let visible = try XCTUnwrap(rig.readReceipt(10...12, pcVolume: phoneVolume, pcPath: rig.backup.path))
        XCTAssertThrowsError(try rig.archive.importReceipt(visible)) {
            XCTAssertEqual($0 as? CoreError, .malformed)
        }
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true))
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        // The same number on a destination the phone cannot see is not evidence of a shared volume.
        let pcOnly = try XCTUnwrap(rig.readReceipt(10...12, pcVolume: phoneVolume))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(pcOnly.destination?.path)))
        try rig.archive.importReceipt(pcOnly)
        // It still needs the owner's offline-copy attestation, exactly like any PC-only receipt.
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .ownerBackupAttestationRequired)
        }
        let authorization = try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true)
        XCTAssertNotNil(authorization.intent.proof?.offlineBackupAttestation)
        XCTAssertNil(authorization.intent.proof?.readBackPath)
    }

    func testOfflineReceiptRequiresOwnerAttestationPersistedInPendingJournal() throws {
        let rig = try AckTrialRig(mounted: false)
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        try rig.importReceipt(10...12)
        XCTAssertNil(rig.archive.backupRoot)
        XCTAssertEqual(rig.archive.reverifyBoundary(scope: rig.scope, oldest: 10, newest: 12).blockedBy,
                       .backupUnavailable(10))
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .ownerBackupAttestationRequired)
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        let authorization = try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true)
        var submitted: UInt32?
        try rig.perform(authorization, status: state) { through, _ in submitted = through }
        XCTAssertEqual(submitted, 12)
        try rig.reopen()
        XCTAssertNotNil(authorization.intent.proof?.offlineBackupAttestation)
        XCTAssertEqual(try rig.archive.ackTrialState(), .pending(authorization.intent))
        try rig.confirm(status(oldest: 13, newest: 14, free: 62), pages: [synthetic(13), synthetic(14)])
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .confirmed)
    }

    func testReadableReceiptPathRequiresLiveCopyEvenWithoutConfiguredMount() throws {
        let rig = try AckTrialRig(mounted: false)
        try rig.capture(10...14)
        let receipt = try XCTUnwrap(rig.readReceipt(10...12, pcPath: rig.backup.path))
        try rig.archive.importReceipt(receipt)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true)
        XCTAssertEqual(authorization.intent.proof?.readBackPath, rig.backup.path)
        XCTAssertNil(authorization.intent.proof?.offlineBackupAttestation)
        try FileManager.default.removeItem(at: rig.backup)
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Readable copy disappeared") })
    }

    func testReimportCannotDowngradePreviouslyReadableReceiptToOfflineAttestation() throws {
        let rig = try AckTrialRig(mounted: false)
        try rig.capture(10...14)
        let receipt = try XCTUnwrap(rig.readReceipt(10...12, pcPath: rig.backup.path))
        try rig.archive.importReceipt(receipt)
        try FileManager.default.removeItem(at: rig.backup)
        XCTAssertThrowsError(try rig.archive.importReceipt(receipt))
        let state = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true))
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
    }

    func testLegacyPCVerifierReceiptCannotAuthorizeEvenWithActiveChallenge() throws {
        let rig = try AckTrialRig(mounted: false)
        try rig.capture(10...14)
        let legacy = try XCTUnwrap(rig.readReceipt(10...12, version: 3))
        XCTAssertTrue(legacy.isAuthenticated(with: AckTrialRig.receiptKey))
        XCTAssertThrowsError(try rig.archive.importReceipt(legacy))
        let relabeled = ExportReceipt(version: ExportReceipt.durableVersion, scope: legacy.scope,
            firstIndex: legacy.firstIndex, lastIndex: legacy.lastIndex, rangeHash: legacy.rangeHash,
            destination: legacy.destination, challenge: legacy.challenge, authentication: legacy.authentication)
        XCTAssertThrowsError(try rig.archive.importReceipt(relabeled))
        let state = try status(oldest: 10, newest: 14, free: 59)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, importReceipt: false, attestOfflineCopy: true))
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
    }

    func testMissingWrongLengthAndChangedReceiptKeysFailClosed() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        for badKey in [nil, Data(repeating: 1, count: 31)] {
            rig.keyStore.key = badKey
            XCTAssertThrowsError(try rig.archive.beginAckTrialReceipt(scope: rig.scope, indices: 10...12)) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .receiptUnavailable)
            }
        }
        rig.keyStore.key = AckTrialRig.receiptKey
        let receipt = try XCTUnwrap(rig.readReceipt(10...12))
        rig.keyStore.key = Data(repeating: 1, count: 32)
        XCTAssertThrowsError(try rig.archive.importReceipt(receipt))
        rig.keyStore.key = AckTrialRig.receiptKey
        try rig.archive.importReceipt(receipt)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12, importReceipt: false)
        rig.keyStore.key = nil
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Key is unavailable") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .receiptUnavailable)
        }
    }

    func testFirmwareWindowStabilityMustBeExplicitlyVerifiedBeforeSubmission() throws {
        let rig = try AckTrialRig(trialConfiguration: .init())
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Unverified firmware") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .firmwareWindowStabilityUnverified)
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    #if os(Linux)
    func testPCVerifierReceiptAuthenticatesAndBindsDestinationFields() throws {
        var verifier = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { verifier.deleteLastPathComponent() }
        verifier.appendPathComponent("archive_verify.py")
        let environment = ProcessInfo.processInfo.environment
        let python = (environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("python3") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let python, FileManager.default.isReadableFile(atPath: verifier.path) else {
            let message = "The integration fixture requires readable archive_verify.py and python3"
            if environment["CI"]?.lowercased() == "true" { return XCTFail(message) }
            throw XCTSkip(message)
        }
        let base = environment["PENDANT_TEST_BACKUP_BASE"] ?? environment["GITHUB_WORKSPACE"] ?? NSTemporaryDirectory()
        let rig = try AckTrialRig(directory: URL(fileURLWithPath: base, isDirectory: true)
                                  .resolvingSymlinksInPath().appendingPathComponent("pendant-receipt-\(UUID())"),
                                  cleanDirectory: true)
        try rig.capture(10...14)
        let independent = rig.backup
        // The synthetic source is on tmpfs. The signed destination must use the actual disk filesystem.
        let source = URL(fileURLWithPath: "/dev/shm").appendingPathComponent("pendant-receipt-source-\(UUID())")
        try FileManager.default.copyItem(at: rig.root.appendingPathComponent("raw"), to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        XCTAssertNotEqual(try Archive.localVolumeIdentity(source), try Archive.localVolumeIdentity(independent))
        try Data(UUID().uuidString.utf8).write(to: independent.appendingPathComponent(".pendant-destination-id"))
        let keyFile = rig.directory.appendingPathComponent("synthetic-receipt.key")
        try LocalFiles().writeOnce(AckTrialRig.receiptKey, to: keyFile)
        let challenge = try rig.archive.beginAckTrialReceipt(scope: rig.scope, indices: 10...12)
        let pc = Process()
        pc.executableURL = python
        pc.arguments = [verifier.path, "pendant-receipt", independent.path, "--device", rig.scope.device,
                        "--session", "7", "--epoch", rig.scope.epoch, "--first", "10", "--last", "12",
                        "--challenge", challenge.uuidString, "--key-file", keyFile.path, "--source-dir", source.path]
        let output = Pipe()
        pc.standardOutput = output
        try pc.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        pc.waitUntilExit()
        XCTAssertEqual(pc.terminationStatus, 0)

        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var destination = try XCTUnwrap(fields["destination"] as? [String: Any])
        destination["path"] = "/another-pc-backup"
        fields["destination"] = destination
        let tampered = try JSONDecoder().decode(ExportReceipt.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertThrowsError(try rig.archive.importReceipt(tampered))

        let receipt = try JSONDecoder().decode(ExportReceipt.self, from: bytes)
        try rig.archive.importReceipt(receipt)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let trial = try rig.prepare(state, 10...14, through: 12, importReceipt: false)
        try rig.perform(trial, status: state) { through, _ in XCTAssertEqual(through, 12) }
    }
    #endif

    func testSubmissionCannotSurviveExpiryAbandonmentOrRestart() throws {
        let invalidations: [(AckPlanner.Refusal, (AckTrialRig) throws -> UUID?)] = [
            (.authorizationExpired, { rig in
                rig.clock.now = rig.clock.now.advanced(by: .seconds(31))
                return rig.connection
            }),
            (.noPendingTrial, { rig in try rig.archive.abandonPendingAckTrial(); return rig.connection }),
            (.authorizationUnavailable, { rig in try rig.reopen(); return rig.connection }),
            (.statusChanged, { _ in UUID() })
        ]
        for (expected, invalidate) in invalidations {
            let rig = try AckTrialRig()
            try rig.capture(10...14)
            let state = try status(oldest: 10, newest: 14, free: 59)
            let authorization = try rig.prepare(state, 10...14, through: 12)
            var sent = false
            // The connection check can invalidate earlier observations.
            var probed = false
            var invalidationError: Error?
            XCTAssertThrowsError(try rig.perform(authorization, status: state, activeConnection: {
                probed = true
                do { return try invalidate(rig) }
                catch { invalidationError = error; return nil }
            }) { _, _ in sent = true }) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, expected)
            }
            XCTAssertTrue(probed)
            XCTAssertNil(invalidationError)
            XCTAssertFalse(sent)
            XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in sent = true }) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
            }
            XCTAssertFalse(sent)
        }
    }

    func testReusedIndicesAndCountersWithChangedPrefixCannotSubmit() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let changed = synthetic(11, packet: Data([0xb8]) + Data(repeating: 30, count: 39))
        let pages = (UInt32(10)...14).map { $0 == 11 ? changed : synthetic($0) }
        XCTAssertEqual(FlashPage(storageBuffer: changed).index, 11)
        XCTAssertEqual(FlashPage(storageBuffer: changed).session, rig.scope.session)
        XCTAssertNotEqual(changed, synthetic(11))
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12, pages: pages)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .captureMismatch)
        }
        let authorization = try rig.prepare(state, 10...14, through: 12)
        XCTAssertThrowsError(try rig.perform(authorization, status: state, pages: pages) { _, _ in
            XCTFail("Reused recorder prefix was freed")
        }) { XCTAssertEqual($0 as? AckPlanner.Refusal, .captureMismatch) }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testTrialCaptureRequiresFreshCorrelatedUnfilteredBatch() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        try rig.importReceipt(10...12)
        let pages = (UInt32(10)...14).map { synthetic($0) }
        for (connection, request, start, deliveries) in [
            (Optional(UUID()), nil, rig.clock.now, pages),
            (nil, Optional(UUID()), rig.clock.now, pages),
            (nil, nil, rig.clock.now.advanced(by: .seconds(-1)), pages),
            (nil, nil, rig.clock.now, Array(pages.dropLast()) + [pages[0]])
        ] {
            XCTAssertThrowsError(try rig.archive.prepareAckTrial(before: rig.snapshot(state),
                syntheticWindow: 10...14, through: 12, download: { expectedConnection, expectedRequest in
                    .init(connectionID: connection ?? expectedConnection, requestID: request ?? expectedRequest,
                          startedAt: start, stoppedAt: rig.clock.now, pages: deliveries)
                })) { XCTAssertEqual($0 as? AckPlanner.Refusal, .captureMismatch) }
            XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        }
        _ = try rig.prepare(state, 10...14, through: 12, importReceipt: false, pages: pages.reversed())
    }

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
            syntheticWindow: (last - 1)...last, through: last - 1, download: rig.download((last - 1)...last))) {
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
        XCTAssertThrowsError(try rig.perform(plan, status: before) { _, _ in XCTFail("Restart must disable the write") }) {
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
        XCTAssertThrowsError(try rig.perform(authorization, status: actual) { _, _ in XCTFail("Unsafe write") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .statusChanged)
        }
        XCTAssertThrowsError(try rig.perform(authorization, status: reviewed) { _, _ in XCTFail("Unexpected retry") }) {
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
            let authorization = try rig.prepare(state, 10...14, through: 12, reviewed: reviewed)
            XCTAssertThrowsError(try rig.archive.performAckTrialWrite(authorization, download: rig.download(10...14), readStatus: { request in
                if mismatch == .statusChanged {
                    return rig.snapshot(state, connection: UUID(), request: request)
                }
                return reviewed
            }, activeConnection: { rig.connection }, submit: { _, _ in XCTFail("Unexpected write") })) {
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
        XCTAssertThrowsError(try rig.archive.prepareAckTrial(before: stale, syntheticWindow: 10...14, through: 12, download: rig.download(10...14))) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .staleStatus)
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        rig.clock.now = rig.clock.now.advanced(by: .seconds(31))
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Expired write") }) {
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
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Status became stale") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .staleStatus)
        }

        let missingCopy = try AckTrialRig()
        try missingCopy.capture(10...14)
        let beforeRemoval = try missingCopy.prepare(state, 10...14, through: 12)
        let entry = try XCTUnwrap(missingCopy.archive.entries.first { $0.index == 11 })
        try FileManager.default.removeItem(at: missingCopy.backup.appendingPathComponent(entry.rawPath))
        XCTAssertThrowsError(try missingCopy.perform(beforeRemoval, status: state) { _, _ in XCTFail("Backup disappeared") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(11)))
        }
    }

    func testConnectionCallbackCannotRemoveBackupAfterFinalReadBack() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 11 })
        XCTAssertThrowsError(try rig.perform(authorization, status: state, activeConnection: {
            do { try FileManager.default.removeItem(at: rig.backup.appendingPathComponent(entry.rawPath)) }
            catch { XCTFail("Could not remove test page: \(error)") }
            return rig.connection
        }, submit: { _, _ in XCTFail("Backup disappeared in the connection callback") })) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(11)))
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testRecoveryEvidenceDuringCapturePreventsPublishingAnIntent() throws {
        let state = try status(oldest: 10, newest: 14, free: 59)
        for conflict in [false, true] {
            let rig = try AckTrialRig()
            try rig.capture(10...14)
            try rig.importReceipt(10...12)
            let download = rig.download(10...14)
            XCTAssertThrowsError(try rig.archive.prepareAckTrial(before: rig.snapshot(state),
                syntheticWindow: 10...14, through: 12, download: { connection, request in
                    try rig.archive.preserveUnverifiedCapture(Data([0xff]), index: 11, conflictingReplay: conflict)
                    return try download(connection, request)
                })) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.storageFailure))
            }
            XCTAssertEqual(try rig.archive.ackTrialDisposition(), .none)
        }
    }

    func testRecoveryEvidenceDuringKeyLookupBlocksSubmissionAndReconciliation() throws {
        let before = try status(oldest: 10, newest: 14, free: 59)
        let after = try status(oldest: 13, newest: 14, free: 62)
        for conflict in [false, true] {
            let rig = try AckTrialRig()
            try rig.capture(10...14)
            let authorization = try rig.prepare(before, 10...14, through: 12)
            rig.keyStore.beforeLoad = {
                try rig.archive.preserveUnverifiedCapture(Data([0xff]), index: 11, conflictingReplay: conflict)
            }
            defer { rig.keyStore.beforeLoad = nil }
            XCTAssertThrowsError(try rig.perform(authorization, status: before) { _, _ in XCTFail("Submitted with recovery evidence") }) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.storageFailure))
            }
            rig.keyStore.beforeLoad = nil
            try rig.reopen()
            XCTAssertThrowsError(try rig.confirm(after, pages: [synthetic(13), synthetic(14)])) {
                XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.storageFailure))
            }
            XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
        }
    }

    func testKeyLookupCallbackCannotRemoveBackupAfterFinalReadBack() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 11 })
        rig.keyStore.beforeLoad = {
            try FileManager.default.removeItem(at: rig.backup.appendingPathComponent(entry.rawPath))
        }
        defer { rig.keyStore.beforeLoad = nil }
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Backup disappeared during key lookup") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(11)))
        }
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testFinalReadBackCatchesEarlierBackupRemovalDuringDecodeVerification() throws {
        var victim: URL?
        let rig = try AckTrialRig { entry in
            if entry.index == 12, let path = victim {
                do { try FileManager.default.removeItem(at: path) }
                catch { XCTFail("Could not remove test page: \(error)") }
                victim = nil
            }
            return true
        }
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 10 })
        victim = rig.backup.appendingPathComponent(entry.rawPath)
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in XCTFail("Earlier backup disappeared") }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .boundary(.backupUnavailable(10)))
        }
        XCTAssertNil(victim)
    }

    func testAuthorizationIsSingleUseEvenWhenWriterThrows() throws {
        let rig = try AckTrialRig()
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        var writes = 0
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { through, connection in
            XCTAssertEqual(connection, rig.connection)
            XCTAssertEqual(through, 12)
            writes += 1
            throw CoreError.storageFailure
        }) { XCTAssertEqual($0 as? CoreError, .storageFailure) }
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in writes += 1 }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
    }

    func testDiskFullFaultRevokesPreparedAuthorizationEvenAfterRetry() throws {
        let files = FaultInjectingFiles()
        let rig = try AckTrialRig(files: files)
        try rig.capture(10...14)
        let state = try status(oldest: 10, newest: 14, free: 59)
        let authorization = try rig.prepare(state, 10...14, through: 12)
        files.fail = { operation, url in
            if operation == "write" && url.pathExtension == "page" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        XCTAssertThrowsError(try rig.capture(15...15))
        XCTAssertEqual(rig.archive.state, .faulted(.diskFull))
        files.fail = nil
        try rig.archive.retryAfterFreeingSpace()
        XCTAssertEqual(rig.archive.state, .ready)
        var writes = 0
        XCTAssertThrowsError(try rig.perform(authorization, status: state) { _, _ in writes += 1 }) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .authorizationUnavailable)
        }
        XCTAssertEqual(writes, 0)
        // The durable journal survives, so the trial cannot be silently re-prepared either.
        XCTAssertEqual(try rig.archive.ackTrialDisposition(), .pending)
        XCTAssertThrowsError(try rig.prepare(state, 10...14, through: 12)) {
            XCTAssertEqual($0 as? AckPlanner.Refusal, .trialAlreadyRecorded)
        }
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
        XCTAssertThrowsError(try rig.perform(authorization, status: before) { _, _ in XCTFail("Abandoned write") }) {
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
        try rig.perform(plan, status: before) { through, _ in
            try SimulatedFlash.checkGoldenPacket(through: through, messageIndex: 3, requestID: 4,
                                                 expected: hex(try XCTUnwrap(vector["hex"] as? String)))
        }
    }

    func testSimulatedFlashReclaimsExactlyTheVerifiedPrefix() throws {
        let rig = try AckTrialRig()
        var flash = SimulatedFlash(indices: 10...14)
        let before = try flash.snapshot()
        try rig.capture(10...14)
        let plan = try rig.prepare(before, 10...14, through: 12)
        let suffix = flash.pages.filter { $0.key > plan.intent.upTo }
        try rig.perform(plan, status: before) { through, _ in
            try flash.submit(through: through)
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
            try rig.perform(plan, status: before) { through, _ in
                try flash.submit(through: through)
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

private final class FaultInjectingFiles: DurableFiles {
    let base = LocalFiles()
    var fail: ((String, URL) throws -> Void)?
    func read(_ url: URL) throws -> Data { try fail?("read", url); return try base.read(url) }
    func writeOnce(_ bytes: Data, to url: URL) throws { try fail?("write", url); try base.writeOnce(bytes, to: url) }
    func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
        try fail?("append", url)
        try base.append(bytes, through: handle, at: url)
    }
}

private final class TestReceiptKeyStore: ReceiptKeyStore {
    var key: Data? = AckTrialRig.receiptKey
    var beforeLoad: (() throws -> Void)?

    func loadKey() throws -> Data? {
        try beforeLoad?()
        return key
    }
}

private final class AckTrialRig {
    static let receiptKey = Data(repeating: 0x3c, count: 32)
    let directory: URL
    let root: URL
    let backup: URL
    let scope: PageScope
    let clock: AckTrialClock
    let connection = UUID()
    let keyStore = TestReceiptKeyStore()
    var archive: Archive
    private let ownsDirectory: Bool
    private let mounted: Bool
    let volumeIdentity: (URL) throws -> String
    private let trialConfiguration: AckPlanner.TrialConfiguration

    init(directory: URL? = nil, cleanDirectory: Bool = false, local: LocalFiles = LocalFiles(),
         files: (any DurableFiles)? = nil, clock: AckTrialClock = AckTrialClock(),
         separateVolume: Bool = true, mounted: Bool = true,
         trialConfiguration: AckPlanner.TrialConfiguration = .init(firmwareWindowStabilityVerified: true),
         decode: @escaping (LedgerEntry) -> Bool = { _ in true }) throws {
        self.directory = directory ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pendant-ack-trial-\(UUID().uuidString)")
        ownsDirectory = directory == nil || cleanDirectory
        root = self.directory.appendingPathComponent("primary")
        backup = self.directory.appendingPathComponent("backup")
        self.clock = clock
        self.mounted = mounted
        self.trialConfiguration = trialConfiguration
        let backupPath = backup.path
        let primaryPath = root.path
        volumeIdentity = { url in
            if separateVolume, url.path == primaryPath || url.path.hasPrefix(primaryPath + "/") {
                return "posix:\(UInt64.max - 2)"
            }
            if separateVolume, url.path == backupPath || url.path.hasPrefix(backupPath + "/") {
                return "posix:\(UInt64.max - 1)"
            }
            return try Archive.localVolumeIdentity(url)
        }
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        scope = try PageScope(device: "synthetic-device", session: 7, epoch: "synthetic-epoch")
        archive = try Archive(root: root, backupRoot: mounted ? backup : nil, local: local, files: files, ackNow: { clock.now },
                              receiptKeyStore: keyStore, trialConfiguration: trialConfiguration, volumeIdentity: volumeIdentity,
                              decodeVerified: { entry, _ in decode(entry) })
    }

    deinit {
        archive.close()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func reopen() throws {
        archive.close()
        let clock = self.clock
        archive = try Archive(root: root, backupRoot: mounted ? backup : nil, ackNow: { clock.now },
                              receiptKeyStore: keyStore, trialConfiguration: trialConfiguration,
                              volumeIdentity: volumeIdentity, decodeVerified: { _, _ in true })
    }

    func capture(_ indices: ClosedRange<UInt32>) throws {
        for index in indices {
            try archive.capture(storageBuffer: synthetic(index), scope: scope, index: index, day: "2026-11-20")
        }
        if !mounted {
            for entry in archive.entries where indices.contains(entry.index) {
                let copy = backup.appendingPathComponent(entry.rawPath)
                try LocalFiles().writeOnce(Data(contentsOf: root.appendingPathComponent(entry.rawPath)), to: copy)
            }
        }
    }

    func snapshot(_ state: StorageState, scope: PageScope? = nil, connection: UUID? = nil,
                  request: UUID = UUID()) -> AckPlanner.Status {
        .init(scope: scope ?? self.scope, state: state, connectionID: connection ?? self.connection,
              requestID: request, receivedAt: clock.now)
    }

    func readReceipt(_ indices: ClosedRange<UInt32>, pcVolume: String = "posix:\(UInt64.max)",
                     pcPath: String? = nil, version: Int = ExportReceipt.durableVersion) throws -> ExportReceipt? {
        let entries = archive.entries.filter { indices.contains($0.index) }.sorted { $0.index < $1.index }
        guard entries.count == Int(indices.count),
              entries.allSatisfy({ FileManager.default.fileExists(atPath: backup.appendingPathComponent($0.rawPath).path) })
        else { return nil }
        let marker = backup.appendingPathComponent(".pendant-destination-id")
        if !FileManager.default.fileExists(atPath: marker.path) {
            try LocalFiles().writeOnce(Data(UUID().uuidString.utf8), to: marker)
        }
        let id = try XCTUnwrap(UUID(uuidString: String(contentsOf: marker, encoding: .utf8)))
        let challenge = try archive.beginAckTrialReceipt(scope: scope, indices: indices)
        var digest = ExportReceipt.start(scope, first: indices.lowerBound, last: indices.upperBound)
        var hashes: [String: String] = [:]
        for entry in entries {
            let hash = SHA256.hex(try Data(contentsOf: backup.appendingPathComponent(entry.rawPath)))
            hashes[String(entry.index)] = hash
            digest = ExportReceipt.extend(digest, index: entry.index, sha256: hash)
        }
        let destination = ExportReceipt.Destination(id: id, verifiedAt: Int64(Date().timeIntervalSince1970),
            pageHashes: hashes, volumeIdentity: pcVolume, path: pcPath ?? (mounted ? backup.path : "/pc-only/\(id)"))
        let proof = ExportReceipt.authenticate(version: version, destination: destination, challenge: challenge,
                                               rangeHash: digest, key: Self.receiptKey)
        return ExportReceipt(version: version, scope: scope, firstIndex: indices.lowerBound, lastIndex: indices.upperBound,
                             rangeHash: digest, destination: destination, challenge: challenge, authentication: proof)
    }

    func importReceipt(_ indices: ClosedRange<UInt32>) throws {
        if let receipt = try readReceipt(indices) { try archive.importReceipt(receipt) }
    }

    func download(_ indices: ClosedRange<UInt32>, pages: [Data]? = nil) -> AckPlanner.Download {
        { connection, request in
            .init(connectionID: connection, requestID: request, startedAt: self.clock.now, stoppedAt: self.clock.now,
                  pages: pages ?? indices.map { synthetic($0) })
        }
    }

    func prepare(_ before: StorageState, _ window: ClosedRange<UInt32>, through: UInt32, importReceipt: Bool = true,
                 pages: [Data]? = nil, reviewed: AckPlanner.Status? = nil,
                 attestOfflineCopy: Bool = false) throws -> Archive.AckAuthorization {
        if importReceipt, try archive.ackTrialDisposition() == .none, before.oldest <= through {
            try self.importReceipt(before.oldest...through)
        }
        return try archive.prepareAckTrial(before: reviewed ?? snapshot(before), syntheticWindow: window,
                                          through: through, attestOfflineCopy: attestOfflineCopy,
                                          download: download(window, pages: pages))
    }

    func perform(_ authorization: Archive.AckAuthorization, status: StorageState,
                 pages: [Data]? = nil, activeConnection: (() -> UUID?)? = nil,
                 submit: (UInt32, UUID) throws -> Void) throws {
        let window = authorization.intent.oldest...authorization.intent.newest
        try archive.performAckTrialWrite(authorization, download: download(window, pages: pages),
            readStatus: { snapshot(status, request: $0) },
            activeConnection: activeConnection ?? { self.connection }, submit: submit)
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
private struct SimulatedFlash: Codable {
    private(set) var pages: [UInt32: Data]

    init(indices: ClosedRange<UInt32>) {
        pages = Dictionary(uniqueKeysWithValues: indices.map { ($0, synthetic($0)) })
    }

    func snapshot() throws -> StorageState {
        try status(oldest: XCTUnwrap(pages.keys.min()), newest: XCTUnwrap(pages.keys.max()), free: 64 - UInt64(pages.count))
    }

    static func checkGoldenPacket(through: UInt32, messageIndex: UInt32, requestID: UInt64,
                                  expected: Data) throws {
        XCTAssertEqual(try encode(through: through, messageIndex: messageIndex, requestID: requestID), expected)
    }

    mutating func submit(through: UInt32) throws {
        let packet = try Self.encode(through: through, messageIndex: 0, requestID: 1)
        // Inclusive reclamation from pendant-cli's pinned proto/server.proto:72-74,170.
        let payload = try Wire.fields(Fragment(packet: packet).payload)
        let command = try Wire.fields(XCTUnwrap(Wire.message(payload, 7)))
        let cutoff = try XCTUnwrap(UInt32(exactly: XCTUnwrap(Wire.unique(command, 1)?.value)))
        pages = pages.filter { $0.key > cutoff }
    }

    private static func encode(through: UInt32, messageIndex: UInt32, requestID: UInt64) throws -> Data {
        guard requestID > 0, requestID <= Int64.max else { throw CoreError.malformed }
        // Omi@fab07e226686d94f8ae506f5f83c64de947f53b6 app/ios/Runner/Limitless/LimitlessProtocol.swift:85-97,117-123.
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:72-74,161-171.
        let payload = Wire.bytes(7, Wire.integer(1, UInt64(through)))
            + Wire.bytes(30, Wire.integer(1, requestID) + Wire.integer(2, 0))
        return Wire.integer(1, UInt64(messageIndex)) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, payload)
    }
}
#endif
