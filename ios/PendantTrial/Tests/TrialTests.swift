import Foundation
import XCTest
import PendantCore
@testable import PendantTrial

final class TrialTests: XCTestCase {
    @MainActor
    func testUnconfirmedBatchStopSurvivesRelaunchAndRequiresCleanup() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let device = UUID()
        let (trial, radio) = startTrial(in: documents, device: device)
        radio.event?(.payload(notification(page(10))))
        let original = try XCTUnwrap(TrialFiles.loadRecovery(in: documents))

        trial.abort("Operator stop")
        XCTAssertEqual(radio.commands, [.status, .status, .startBatch, .stopBatch])
        radio.event?(.wrote(.stopBatch))
        XCTAssertEqual(radio.commands.last, .status)
        XCTAssertEqual(trial.phase, .stopping)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), original)
        radio.event?(.disconnected)
        XCTAssertEqual(trial.phase, .done)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), original)
        let window = try PreviousWindow(id: original.window, documents: documents)
        XCTAssertTrue(window.interrupted)
        XCTAssertEqual(window.expected, [10, 11, 12])
        XCTAssertEqual(try readReport(original.window, in: documents).first.map(\.index), [10])

        let nextRadio = RecordingRadio()
        let relaunched = TrialSession(radio: nextRadio, documents: documents)
        XCTAssertEqual(relaunched.recovery, .available(original.window, abandoned: false))
        relaunched.find()
        relaunched.resume(UUID())
        XCTAssertEqual(relaunched.phase, .idle)
        reconnect(relaunched, radio: nextRadio, device: device, window: original.window)
        XCTAssertEqual(nextRadio.commands, [.stopBatch])
        nextRadio.event?(.payload(stopStatus(request: 2)))
        XCTAssertEqual(nextRadio.commands, [.stopBatch])
        nextRadio.event?(.wrote(.stopBatch))
        XCTAssertEqual(nextRadio.commands, [.stopBatch, .status])
        for rejected in [stopStatus(request: 1), stopStatus(request: 2, mode: 1), stopStatus(request: 1, mode: nil),
                         stopStatus(request: 2, error: true), stopStatus(request: nil)] {
            nextRadio.event?(.payload(rejected))
            XCTAssertEqual(relaunched.phase, .clearingBatch)
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), original)
        }
        nextRadio.event?(.payload(stopStatus(request: 2, mode: nil)))
        XCTAssertEqual(relaunched.phase, .connecting)
        nextRadio.event?(.ready)
        nextRadio.event?(.payload(storageStatus(newest: 12)))
        XCTAssertEqual(nextRadio.commands, [.stopBatch, .status, .status, .startBatch])
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), original)
        relaunched.abort("Operator stop")
        confirmStop(radio: nextRadio)
        XCTAssertEqual(relaunched.phase, .done)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents),
                       .init(window: original.window, cleanupPending: false, peripheral: device))
    }

    @MainActor
    func testPartialDownloadAndFailedReconnectKeepOriginalWindow() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let device = UUID()
        let (trial, radio) = startTrial(in: documents, device: device)
        let original = try XCTUnwrap(TrialFiles.loadRecovery(in: documents))
        radio.event?(.payload(notification(page(10))))
        radio.event?(.failed("Synthetic receive failure"))
        confirmStop(radio: radio)
        XCTAssertEqual(trial.phase, .done)
        let stopped = TrialFiles.Recovery(window: original.window, cleanupPending: false, peripheral: device)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), stopped)
        let partial = try readReport(original.window, in: documents)
        XCTAssertNil(partial.finished)
        XCTAssertEqual(partial.first.map(\.index), [10])

        // Beginning another pass can be interrupted before its new connection opens.
        try TrialFiles.saveRecovery(original, replacing: stopped, in: documents)
        let retryRadio = RecordingRadio()
        let retry = TrialSession(radio: retryRadio, documents: documents)
        reconnect(retry, radio: retryRadio, device: device, window: original.window)
        confirmStop(radio: retryRadio)
        retryRadio.event?(.failed("Synthetic reconnect failure"))
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), stopped)
        XCTAssertEqual(try readReport(original.window, in: documents).first, partial.first)

        let finalRadio = RecordingRadio()
        let final = TrialSession(radio: finalRadio, documents: documents)
        reconnect(final, radio: finalRadio, device: device, window: original.window)
        XCTAssertEqual(finalRadio.commands, [.status])
        finalRadio.event?(.payload(storageStatus(newest: 12)))
        XCTAssertEqual(finalRadio.commands, [.status, .startBatch])
        final.abort("End synthetic trial")
    }

    @MainActor
    func testWindowClosesOnlyWhenBothPassesMatch() async throws {
        for changed in [false, true] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents) }
            let (trial, radio) = startTrial(in: documents)
            let original = try XCTUnwrap(TrialFiles.loadRecovery(in: documents))
            radio.event?(.payload(notification(page(10), page(11), page(12))))
            confirmStop(radio: radio)
            XCTAssertEqual(trial.phase, .connecting)
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents)?.window, original.window)
            XCTAssertNil(try readReport(original.window, in: documents).finished)
            radio.event?(.ready)
            radio.event?(.payload(storageStatus(newest: 12)))
            radio.event?(.payload(notification(page(10, sequence: changed ? 1 : 0), page(11), page(12))))
            confirmStop(radio: radio)
            XCTAssertEqual(trial.phase, .done)
            let report = try readReport(original.window, in: documents)
            XCTAssertEqual(report.first.map(\.index), [10, 11, 12])
            XCTAssertEqual(report.second.map(\.index), report.first.map(\.index))
            XCTAssertEqual(report.finished != nil, !changed)
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents)?.window, changed ? original.window : nil)
        }
    }

    @MainActor
    func testExplicitAbandonPreservesEvidenceAndOutstandingCleanup() async throws {
        for cleanupPending in [true, false] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents) }
            let saved = try savedWindow(in: documents, cleanupPending: cleanupPending)
            let radio = RecordingRadio()
            let trial = TrialSession(radio: radio, documents: documents)
            trial.abandon(UUID())
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)
            trial.abandon(saved.record.window)
            XCTAssertTrue(radio.commands.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: saved.report.path))
            if cleanupPending {
                XCTAssertEqual(try TrialFiles.loadRecovery(in: documents),
                               .init(window: saved.record.window, cleanupPending: true, abandoned: true))
                trial.find()
                XCTAssertEqual(trial.phase, .idle)
                reconnect(trial, radio: radio, device: saved.device, window: saved.record.window)
                XCTAssertEqual(radio.commands, [.stopBatch])
                confirmStop(radio: radio)
                XCTAssertEqual(radio.commands, [.stopBatch, .status])
                XCTAssertEqual(trial.phase, .done)
            }
            XCTAssertNil(try TrialFiles.loadRecovery(in: documents))
            XCTAssertTrue(FileManager.default.fileExists(atPath: saved.report.path))
        }
    }

    @MainActor
    func testLockedMarkerAndReportBlockNewBatchesUntilRecoveryCanBeRead() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let saved = try savedWindow(in: documents)
        let marker = TrialFiles.evidenceDirectory(in: documents).appending(path: ".active-batch")
        let legacy = Data(saved.record.window.uuidString.utf8)
        try legacy.write(to: marker)
        for lockedFile in [marker, saved.report] {
            var locked = true
            let radio = RecordingRadio()
            let trial = TrialSession(radio: radio, documents: documents, readRecovery: { url in
                if locked && url == lockedFile {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            })
            XCTAssertEqual(trial.recovery, .blocked)
            trial.find()
            trial.resume(saved.record.window)
            trial.confirmRecorderIdle(window: saved.record.window, peripheral: saved.device)
            trial.abandon(saved.record.window)
            XCTAssertTrue(trial.message.contains("New batches are blocked"))
            XCTAssertTrue(radio.lookups.isEmpty)
            locked = false
            trial.reloadRecovery() // Same entry point as the protected-data notification.
            XCTAssertEqual(trial.recovery, .available(saved.record.window, abandoned: false))
            XCTAssertEqual(try Data(contentsOf: marker), legacy)
        }
    }

    @MainActor
    func testInvalidMarkerOrReportBlocksNewBatches() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let marker = documents.appending(path: ".active-batch")
        let bad = Data([255, 0, 1])
        try bad.write(to: marker)
        let radio = RecordingRadio()
        let trial = TrialSession(radio: radio, documents: documents)
        trial.find()
        XCTAssertEqual(trial.recovery, .blocked)
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(try Data(contentsOf: marker), bad)
        try FileManager.default.removeItem(at: marker)
        let saved = try savedWindow(in: documents)
        try bad.write(to: saved.report)
        trial.reloadRecovery()
        trial.find()
        XCTAssertEqual(trial.recovery, .blocked)
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)
    }

    @MainActor
    func testCleanupDeadlineAcrossRelaunchRequiresFreshIdleEvidence() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let saved = try savedWindow(in: documents)
        let sleeper = ManualSleeper()
        let retryRadio = RecordingRadio()
        let retry = TrialSession(radio: retryRadio, documents: documents, sleep: { await sleeper.sleep($0) })
        reconnect(retry, radio: retryRadio, device: saved.device, window: saved.record.window)
        retryRadio.event?(.wrote(.stopBatch))
        XCTAssertEqual(retryRadio.commands, [.stopBatch, .status])
        let deadline = try XCTUnwrap(retry.deadline)
        try await sleeper.waitUntilScheduled(10)
        await sleeper.expire(10)
        await deadline.value
        XCTAssertEqual(retry.phase, .done)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)
        XCTAssertTrue(try recoveryEvents(in: documents).isEmpty)
        await sleeper.expireAll()

        let radio = RecordingRadio()
        let relaunched = TrialSession(radio: radio, documents: documents)
        relaunched.find()
        relaunched.confirmRecorderIdle(window: saved.record.window, peripheral: UUID())
        relaunched.confirmRecorderIdle(window: UUID(), peripheral: saved.device)
        XCTAssertTrue(radio.commands.isEmpty)
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)

        relaunched.confirmRecorderIdle(window: saved.record.window, peripheral: saved.device)
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents)?.cleanupPending, false)
        let evidence = try XCTUnwrap(recoveryEvents(in: documents).first)
        XCTAssertEqual(evidence.action, .operatorObservedIdle)
        XCTAssertEqual(evidence.peripheral, saved.device)
        XCTAssertEqual(evidence.window, saved.record.window)
        XCTAssertNil(evidence.requestID)
        reconnect(relaunched, radio: radio, device: saved.device, window: saved.record.window)
        XCTAssertEqual(radio.commands, [.status])
        radio.event?(.payload(storageStatus(newest: 12)))
        XCTAssertEqual(radio.commands, [.status, .startBatch])
        relaunched.abort("End synthetic trial")
    }

    @MainActor
    func testFreshStatusProbeRequiresCorrelatedOffAndSendsOnlyStatus() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let saved = try savedWindow(in: documents)
        let radio = RecordingRadio()
        let trial = TrialSession(radio: radio, documents: documents)
        trial.retryBatchCleanup(freshStatusOnly: true)
        XCTAssertEqual(radio.lookups, [saved.device])
        radio.event?(.found(saved.device, "Test Pendant"))
        radio.event?(.ready)
        XCTAssertEqual(radio.commands, [.status])
        for reply in [stopStatus(request: nil), stopStatus(request: 2, mode: nil), stopStatus(request: 1, mode: 1)] {
            radio.event?(.payload(reply))
            XCTAssertEqual(trial.phase, .clearingBatch)
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)
        }
        radio.event?(.payload(stopStatus(request: 1, mode: nil)))
        XCTAssertEqual(trial.phase, .done)
        XCTAssertEqual(radio.commands, [.status])
        XCTAssertEqual(try TrialFiles.loadRecovery(in: documents)?.cleanupPending, false)
        let evidence = try XCTUnwrap(recoveryEvents(in: documents).first)
        XCTAssertEqual(evidence.action, .correlatedFreshStatus)
        XCTAssertEqual(evidence.requestID, 1)
    }

    @MainActor
    func testUnverifiableReportsAllowCleanupThenLoggedAbandonment() async throws {
        for kind in ["legacy range", "missing", "corrupt"] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents) }
            let saved = try savedWindow(in: documents)
            let archive = saved.report.deletingLastPathComponent().appending(path: "preserved.page")
            let raw = page(10)
            try raw.write(to: archive)
            switch kind {
            case "missing":
                try FileManager.default.removeItem(at: saved.report)
            case "corrupt":
                try Data([0xff]).write(to: saved.report)
            default:
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: saved.report)) as? [String: Any])
                var snapshots = try XCTUnwrap(json["snapshots"] as? [[String: Any]])
                snapshots[1]["oldest"] = 11
                json["snapshots"] = snapshots
                try JSONSerialization.data(withJSONObject: json).write(to: saved.report)
            }
            let originalReport = try? Data(contentsOf: saved.report)
            let radio = RecordingRadio()
            let trial = TrialSession(radio: radio, documents: documents)
            XCTAssertEqual(trial.recovery, .blocked)
            XCTAssertEqual(trial.blockedWindow, saved.record.window)
            trial.find()
            trial.resume(saved.record.window)
            trial.abandon(saved.record.window)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)

            if kind == "legacy range" {
                XCTAssertEqual(trial.recoveryPeripheral, saved.device)
            } else {
                trial.retryBatchCleanup()
                XCTAssertTrue(radio.lookups.isEmpty)
                trial.findRecoveryRecorder()
                trial.recoverRecorder(saved.device)
                XCTAssertNil(try TrialFiles.loadRecovery(in: documents)?.peripheral)
                radio.event?(.found(saved.device, "Test Pendant"))
                trial.recoverRecorder(saved.device)
                XCTAssertEqual(try TrialFiles.loadRecovery(in: documents)?.peripheral, saved.device)
                XCTAssertTrue(radio.commands.isEmpty)
            }
            trial.retryBatchCleanup()
            XCTAssertEqual(radio.lookups.last, saved.device)
            radio.event?(.found(saved.device, "Test Pendant"))
            radio.event?(.ready)
            confirmStop(radio: radio)
            XCTAssertEqual(radio.commands, [.stopBatch, .status])
            XCTAssertEqual(trial.phase, .done)

            let relaunched = TrialSession(radio: RecordingRadio(), documents: documents)
            XCTAssertEqual(relaunched.recovery, .blocked)
            XCTAssertNil(relaunched.pendingCleanup)
            let root = TrialFiles.evidenceDirectory(in: documents)
            let marker = try Data(contentsOf: root.appending(path: ".active-batch"))
            relaunched.abandon(saved.record.window)
            XCTAssertEqual(relaunched.recovery, .none)
            XCTAssertNil(try TrialFiles.loadRecovery(in: documents))
            XCTAssertEqual(try Data(contentsOf: archive), raw)
            XCTAssertEqual(try? Data(contentsOf: saved.report), originalReport)
            let preserved = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("abandoned-marker-") })
            XCTAssertEqual(try Data(contentsOf: preserved), marker)
            let events = try recoveryEvents(in: documents)
            XCTAssertEqual(Set(events.map(\.action)),
                           kind == "legacy range" ? [.correlatedStopStatus, .abandoned] : [.recoveredRecorder, .correlatedStopStatus, .abandoned])
            let stop = try XCTUnwrap(events.first { $0.action == .correlatedStopStatus })
            XCTAssertEqual(stop.requestID, 2)
            XCTAssertEqual(stop.peripheral, saved.device)
        }
    }

    @MainActor
    func testLegacyRecoveryMigrationKeepsMarkerReportAndArchiveTogether() async throws {
        for folderAlreadyMoved in [false, true] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents) }
            let saved = try savedWindow(in: documents)
            let root = TrialFiles.evidenceDirectory(in: documents)
            let folder = saved.report.deletingLastPathComponent()
            let legacyFolder = documents.appending(path: folder.lastPathComponent)
            let marker = root.appending(path: ".active-batch")
            let legacyMarker = documents.appending(path: ".active-batch")
            let reportBytes = try Data(contentsOf: saved.report)
            let markerBytes = Data(saved.record.window.uuidString.utf8)
            try markerBytes.write(to: marker)
            let raw = page(10)
            try raw.write(to: folder.appending(path: "archive.page"))
            if !folderAlreadyMoved { try FileManager.default.moveItem(at: folder, to: legacyFolder) }
            try FileManager.default.moveItem(at: marker, to: legacyMarker)

            let trial = TrialSession(radio: RecordingRadio(), documents: documents)
            XCTAssertEqual(trial.recovery, .available(saved.record.window, abandoned: false))
            XCTAssertEqual(try Data(contentsOf: marker), markerBytes)
            XCTAssertEqual(try Data(contentsOf: saved.report), reportBytes)
            XCTAssertEqual(try Data(contentsOf: folder.appending(path: "archive.page")), raw)
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacyMarker.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFolder.path))
            #if os(iOS)
            XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            #endif
            XCTAssertEqual(try TrialFiles.loadRecovery(in: documents), saved.record)
        }
    }

    @MainActor
    func testMalformedEnvelopeAndConflictDoNotSkipLaterPages() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let (trial, radio) = startTrial(in: documents)
        let original = try XCTUnwrap(TrialFiles.loadRecovery(in: documents))
        let malformed = Data([40, 10, 50, 2, 8, 42, 0xff]) // Index can be routed before the malformed tail.
        let conflict = page(11, sequence: 2)
        radio.event?(.payload(notification(malformed, page(11), conflict, page(12)) + Data([0xff])))
        XCTAssertEqual(trial.phase, .stopping)
        confirmStop(radio: radio)
        XCTAssertEqual(trial.phase, .done)
        let report = try readReport(original.window, in: documents)
        XCTAssertEqual(report.pageErrors[0].map(\.index), [10, 11, nil])
        XCTAssertEqual(report.first.map(\.index), [11, 12])
        XCTAssertNil(report.finished)
        let pass = reportURL(original.window, in: documents).deletingLastPathComponent().appending(path: "pass-1")
        let items = try XCTUnwrap(FileManager.default.enumerator(at: pass, includingPropertiesForKeys: nil))
        let pages = items.compactMap { $0 as? URL }.filter { $0.pathExtension == "page" }
        XCTAssertEqual(pages.count, 4)
        let conflictFile = try XCTUnwrap(pages.first { $0.deletingLastPathComponent().lastPathComponent == "conflicts" })
        XCTAssertEqual(try Data(contentsOf: conflictFile), conflict)
        let unverified = try XCTUnwrap(pages.first { $0.deletingLastPathComponent().lastPathComponent == "unverified" })
        XCTAssertEqual(try Data(contentsOf: unverified), malformed)
        let originalFile = try XCTUnwrap(pages.first { $0.lastPathComponent == "11.page" })
        XCTAssertEqual(try Data(contentsOf: originalFile), page(11))
    }

    @MainActor
    func testAmbiguousIndexPreservesEvidenceAndLaterValidPage() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let (trial, radio) = startTrial(in: documents)
        let original = try XCTUnwrap(TrialFiles.loadRecovery(in: documents))
        let outsideThenInside = page(99) + Data([40, 10])
        let insideThenOutside = page(11) + Data([40, 99])
        radio.event?(.payload(notification(outsideThenInside, insideThenOutside, page(10), page(12))))
        XCTAssertEqual(trial.phase, .stopping)
        confirmStop(radio: radio)
        let report = try readReport(original.window, in: documents)
        XCTAssertEqual(report.pageErrors[0].map(\.index), [10, 11])
        XCTAssertEqual(report.first.map(\.index), [10, 12])
        XCTAssertNil(report.finished)
        let unverified = reportURL(original.window, in: documents).deletingLastPathComponent()
            .appending(path: "pass-1/unverified")
        let files = try FileManager.default.contentsOfDirectory(at: unverified, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(try files.map { try Data(contentsOf: $0) }), [outsideThenInside, insideThenOutside])
    }

    @MainActor
    func testEmptyBaselineRejectsOldestAdvanceBeforeBatch() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let (trial, radio) = startTrial(in: documents, oldestAfterRecording: 11, expectBatch: false)
        XCTAssertEqual(trial.phase, .done)
        XCTAssertTrue(trial.message.contains("oldest page changed from 10 to 11"))
        XCTAssertEqual(radio.commands, [.status, .status])
        XCTAssertNil(try TrialFiles.loadRecovery(in: documents))
    }

    @MainActor
    func testExpiredTimerCannotAbortReplacementPhase() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let device = UUID()
        let sleeper = ManualSleeper()
        let radio = RecordingRadio()
        let trial = TrialSession(radio: radio, documents: documents, sleep: { await sleeper.sleep($0) })
        trial.find()
        let stale = try XCTUnwrap(trial.deadline)
        try await sleeper.waitUntilScheduled(90)
        radio.event?(.found(device, "Test Pendant"))
        trial.choose(device)
        let replaced = try XCTUnwrap(trial.deadline)
        try await sleeper.waitUntilScheduled(25)
        // The old sleep returns normally even though its task has been cancelled.
        await sleeper.expire(90)
        await stale.value
        XCTAssertEqual(trial.phase, .connecting)
        radio.event?(.ready)
        let active = try XCTUnwrap(trial.deadline)
        try await sleeper.waitUntilScheduled(15)
        XCTAssertEqual(trial.phase, .status)
        await sleeper.expire(25)
        await replaced.value
        XCTAssertEqual(trial.phase, .status)
        await sleeper.expire(15)
        await active.value
        XCTAssertEqual(trial.phase, .done)
        XCTAssertTrue(trial.message.contains("Timed out"))
    }

    func testOnlyStatusAndBatchCommandsHaveWireEncodings() throws {
        // Full single-fragment BLE writes. The only command tags are 21 and 8.
        let status = [UInt8]([0xaa, 1, 0])
        for command in TrialCommand.allCases {
            let body: [UInt8]
            switch command {
            case .status: body = status
            case .startBatch: body = [0x42, 4, 8, 1, 16, 0]
            case .stopBatch: body = [0x42, 4, 8, 0, 16, 0]
            }
            let request: [UInt8] = [0xf2, 1, 4, 8, 1, 16, 0]
            let expected = [UInt8]([8, 1, 16, 0, 24, 1, 34, UInt8(body.count + request.count)]) + body + request
            XCTAssertEqual(try command.packet(index: 1), Data(expected))
        }
    }

    func testOutboundBoundaryTransmitsOnlyAllowlistedPackets() throws {
        let index: UInt32 = 128
        var writes: [Data] = []
        for command in TrialCommand.allCases {
            let packet = try command.packet(index: index)
            try TrialWriteBoundary.send(packet, index: index) { writes.append($0) }
            XCTAssertEqual(writes.last, packet)
        }
        let forbidden = try CommandPolicy.setTime(milliseconds: 42).encode(messageIndex: index, requestID: UInt64(index))
        let wrongRequest = try TrialCommand.status.packet(index: index + 1)
        for packet in [forbidden, wrongRequest] {
            XCTAssertThrowsError(try TrialWriteBoundary.send(packet, index: index) { writes.append($0) }) {
                XCTAssertEqual($0 as? CoreError, .invalidScope)
            }
        }
        XCTAssertEqual(writes.count, 3)
    }

    func testEmptyStorageAndPendingPages() throws {
        let minusOne = [UInt8](repeating: 255, count: 9) + [1]
        func status(newest: [UInt8]) throws -> TrialStorageSnapshot {
            let fields: [UInt8] = [8, 0, 16] + newest + [24, 3, 32, 9, 40, 10]
            return try TrialStorageSnapshot(payload: Data([42, UInt8(fields.count + 2), 42, UInt8(fields.count)] + fields))
        }
        XCTAssertTrue(try status(newest: minusOne).isEmpty)
        XCTAssertFalse(try status(newest: [0]).isEmpty)
        XCTAssertFalse(try status(newest: [3]).isEmpty)
    }

    func testInterruptedReportCanRestoreOnlyAnEstablishedRecordingWindow() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        var report = TrialReport()
        let files = try TrialFiles(id: report.trial, documents: documents)
        report.peripheral = UUID().uuidString
        func snapshot(newest: UInt8) throws -> TrialStorageSnapshot {
            try TrialStorageSnapshot(payload: Data([42, 12, 42, 10, 8, 10, 16, newest, 24, 3, 32, 8, 40, 20]))
        }
        report.snapshots = try [snapshot(newest: 9), snapshot(newest: 12)]
        report.expected = [10, 11, 12]
        report.commands = ["pass 1 status"]
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, documents: documents))
        report.commands.append("pass 1 startBatch")
        try files.save(report)
        let prior = try PreviousWindow(id: report.trial, documents: documents)
        XCTAssertTrue(prior.interrupted)
        XCTAssertEqual(prior.expected, report.expected)
        report.expected = [10, 12]
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, documents: documents))
        report.expected = [10, 11, 12]
        report.finished = Date()
        try files.save(report)
        XCTAssertFalse(try PreviousWindow(id: report.trial, documents: documents).interrupted)
        report.flashHashesMatch = true
        try files.save(report)
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, documents: documents))
    }

    func testCompleteIndependentArchivesAndChangedEnvelope() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let files = try TrialFiles(id: UUID(), documents: documents)
        let device = UUID()
        func capture(pass: Int, seq: UInt8) throws -> [Fingerprint] {
            try files.start(pass: pass, device: device)
            let raw = Data([16, 3, 32, seq, 40, 9, 50, 2, 8, 42])
            XCTAssertThrowsError(try files.capture(raw, expected: [8]))
            let historical = Data([16, 3, 40, 8, 50, 2, 255, 255])
            XCTAssertEqual(try files.capture(historical, expected: [9], excluded: [8]), .discarded(8))
            XCTAssertThrowsError(try files.capture(historical, expected: [8], excluded: [8]))
            XCTAssertEqual(try files.capture(raw, expected: [9]), .stored(complete: true))
            return try files.finish()
        }
        let a = try capture(pass: 1, seq: 1)
        let b = try capture(pass: 2, seq: 2)
        let result = try TrialFiles.compare(first: a, second: b, expected: [9])
        XCTAssertTrue(result.flash)
        XCTAssertFalse(result.buffer)
        XCTAssertTrue(try TrialFiles.compare(first: a, second: a, expected: [9]).buffer)
        let different = try TrialFiles.fingerprint(FlashPage(storageBuffer: Data([16, 3, 32, 1, 40, 9, 50, 2, 8, 41])))
        XCTAssertFalse(try TrialFiles.compare(first: a, second: [different], expected: [9]).flash)
        XCTAssertThrowsError(try TrialFiles.compare(first: a, second: [], expected: [9]))
        XCTAssertThrowsError(try TrialFiles.compare(first: [], second: [], expected: []))
    }

    func testInWindowEnvelopeIsArchivedBeforeFlashValidation() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents) }
        let files = try TrialFiles(id: UUID(), documents: documents)
        try files.start(pass: 1, device: UUID())
        let emptyFlash = Data([16, 3, 40, 9, 50, 0])
        XCTAssertThrowsError(try files.capture(emptyFlash, expected: [9]))
        let contents = try XCTUnwrap(FileManager.default.enumerator(at: files.folder, includingPropertiesForKeys: nil))
        let pages = contents.compactMap { $0 as? URL }.filter { $0.pathExtension == "page" }
        XCTAssertEqual(pages.count, 1)
        let page = try XCTUnwrap(pages.first)
        XCTAssertEqual(try Data(contentsOf: page), emptyFlash)
        XCTAssertThrowsError(try files.finish())
    }
}

@MainActor
private final class RecordingRadio: TrialRadio {
    var event: ((TrialBluetooth.Event) -> Void)?
    private(set) var commands: [TrialCommand] = []
    private(set) var lookups: [UUID?] = []
    func find(previous: UUID?) { lookups.append(previous) }
    func connect(_ id: UUID) {}
    func write(_ command: TrialCommand) throws -> UInt32 {
        commands.append(command)
        return UInt32(commands.count)
    }
    func disconnect() { event?(.disconnected) }
}

private actor ManualSleeper {
    private var pending: [UInt64: CheckedContinuation<Void, Never>] = [:]

    func sleep(_ nanoseconds: UInt64) async {
        guard !Task.isCancelled else { return }
        await withCheckedContinuation { pending[nanoseconds] = $0 }
    }

    func waitUntilScheduled(_ seconds: UInt64) async throws {
        let nanoseconds = seconds * 1_000_000_000
        for _ in 0..<1_000 {
            if pending[nanoseconds] != nil { return }
            await Task.yield()
        }
        _ = try XCTUnwrap(pending[nanoseconds], "The \(seconds)-second timer was not scheduled")
    }

    func expire(_ seconds: UInt64) {
        pending.removeValue(forKey: seconds * 1_000_000_000)?.resume()
    }

    func expireAll() {
        let continuations = pending.values
        pending = [:]
        for continuation in continuations { continuation.resume() }
    }
}

private func testDocuments() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "PendantTrial-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func storageStatus(oldest: UInt8 = 10, newest: UInt8) -> Data {
    Data([42, 12, 42, 10, 8, oldest, 16, newest, 24, 3, 32, 8, 40, 20])
}

private func stopStatus(request: UInt8?, mode: UInt8? = 0, error: Bool = false) -> Data {
    let status = mode.map { Data([42, 2, 48, $0]) } ?? Data([42, 0])
    guard let request else { return status }
    return status + (error ? Data([50, 4, 8, request, 18, 0]) : Data([50, 2, 8, request]))
}

private func page(_ index: UInt8, sequence: UInt8 = 0) -> Data {
    Data([16, 3, 32, sequence, 40, index, 50, 2, 8, 42])
}

private func notification(_ pages: Data...) -> Data {
    pages.reduce(into: Data()) { $0.append(Data([18, UInt8($1.count)]) + $1) }
}

@MainActor
private func startTrial(in documents: URL, device: UUID = UUID(), oldestAfterRecording: UInt8 = 10,
                        expectBatch: Bool = true) -> (TrialSession, RecordingRadio) {
    let radio = RecordingRadio()
    let trial = TrialSession(radio: radio, documents: documents)
    trial.find()
    radio.event?(.found(device, "Test Pendant"))
    trial.choose(device)
    radio.event?(.ready)
    radio.event?(.payload(storageStatus(newest: 9)))
    XCTAssertEqual(trial.phase, .record)
    trial.recorded()
    radio.event?(.ready)
    radio.event?(.payload(storageStatus(oldest: oldestAfterRecording, newest: 12)))
    if expectBatch { XCTAssertEqual(trial.phase, .receiving) }
    return (trial, radio)
}

@MainActor
private func reconnect(_ trial: TrialSession, radio: RecordingRadio, device: UUID, window: UUID) {
    trial.resume(window)
    radio.event?(.found(device, "Test Pendant"))
    radio.event?(.ready)
}

@MainActor
private func confirmStop(radio: RecordingRadio) {
    XCTAssertEqual(radio.commands.last, .stopBatch)
    radio.event?(.wrote(.stopBatch))
    XCTAssertEqual(radio.commands.last, .status)
    radio.event?(.payload(stopStatus(request: UInt8(radio.commands.count))))
}

private struct ReadReport: Decodable {
    let first: [Fingerprint]
    let second: [Fingerprint]
    let finished: String?
    let pageErrors: [[TrialPageError]]
}

private func reportURL(_ id: UUID, in documents: URL) -> URL {
    TrialFiles.evidenceDirectory(in: documents).appending(path: "Trial-" + id.uuidString).appending(path: "report.json")
}

private func recoveryEvents(in documents: URL) throws -> [TrialFiles.RecoveryEvent] {
    let root = TrialFiles.evidenceDirectory(in: documents)
    return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("recovery-") }
        .map { try JSONDecoder().decode(TrialFiles.RecoveryEvent.self, from: Data(contentsOf: $0)) }
}

private func readReport(_ id: UUID, in documents: URL) throws -> ReadReport {
    try JSONDecoder().decode(ReadReport.self, from: Data(contentsOf: reportURL(id, in: documents)))
}

private func savedWindow(in documents: URL, cleanupPending: Bool = true) throws
-> (record: TrialFiles.Recovery, device: UUID, report: URL) {
    var report = TrialReport()
    let device = UUID()
    report.peripheral = device.uuidString
    report.snapshots = try [9, 12].map { try TrialStorageSnapshot(payload: storageStatus(newest: $0)) }
    report.expected = [10, 11, 12]
    report.commands = ["pass 1 startBatch"]
    let files = try TrialFiles(id: report.trial, documents: documents)
    try files.save(report)
    let recovery = TrialFiles.Recovery(window: report.trial, cleanupPending: cleanupPending)
    try TrialFiles.saveRecovery(recovery, replacing: nil, in: documents)
    return (recovery, device, reportURL(report.trial, in: documents))
}
