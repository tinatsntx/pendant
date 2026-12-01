import Foundation
import XCTest
import PendantCore
@testable import PendantTrial

final class TrialTests: XCTestCase {
    @MainActor
    func testConflictingPrivateAndLegacyMarkersRequireOwnerReview() async throws {
        for hasPrivateJournal in [true, false] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let store = testStore(in: documents)
            let legacy = documents.appending(path: ".active-batch")
            let shared = TrialFiles.evidenceDirectory(in: documents).appending(path: ".active-batch")
            try FileManager.default.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
            if hasPrivateJournal { try store.save(nil, replacing: nil) }
            let privateBytes = try? Data(contentsOf: store.marker)
            let legacyBytes = Data(UUID().uuidString.utf8)
            let sharedBytes = Data(UUID().uuidString.utf8)
            try legacyBytes.write(to: legacy)
            try sharedBytes.write(to: shared)
            let radio = RecordingRadio()
            let trial = makeTrial(radio: radio, documents: documents)
            trial.find()
            XCTAssertEqual(trial.phase, .idle)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertEqual(try Data(contentsOf: legacy), legacyBytes)
            XCTAssertEqual(try Data(contentsOf: shared), sharedBytes)
            guard case .ownerReview(let review) = trial.recovery else { return XCTFail("Expected owner review") }
            var originals = ["Documents/.active-batch": legacyBytes, "Documents/Trial Evidence/.active-batch": sharedBytes]
            originals["Library/Application Support/Pendant Trial Recovery/recovery-state.json"] = privateBytes
            XCTAssertEqual(review.paths, originals.keys.sorted())
            let evidence = shared.deletingLastPathComponent().appending(path: review.filename)
            let snapshot = try Data(contentsOf: evidence)
            XCTAssertEqual(try JSONDecoder().decode([String: Data].self, from: snapshot), originals)

            let relaunched = makeTrial(radio: radio, documents: documents)
            XCTAssertEqual(relaunched.recovery, .ownerReview(review))
            relaunched.abandon(review)
            relaunched.find()
            XCTAssertEqual(relaunched.pendingCleanup, review.id)
            XCTAssertTrue(radio.lookups.isEmpty)
            let device = UUID()
            relaunched.findRecoveryRecorder()
            radio.event?(.found(device, "Test Pendant"))
            relaunched.recoverRecorder(device)
            relaunched.retryBatchCleanup(freshStatusOnly: true)
            radio.event?(.found(device, "Test Pendant"))
            radio.event?(.ready)
            radio.event?(.payload(stopStatus(request: 1)))
            XCTAssertEqual(radio.commands, [.status])
            XCTAssertNil(try store.load().active)
            XCTAssertEqual(makeTrial(radio: RecordingRadio(), documents: documents).recovery, .none)
            XCTAssertEqual(try Data(contentsOf: legacy), legacyBytes)
            XCTAssertEqual(try Data(contentsOf: shared), sharedBytes)
            XCTAssertEqual(try Data(contentsOf: evidence), snapshot)
            XCTAssertEqual(try Data(contentsOf: store.directory.appending(path: review.filename)), snapshot)
        }
    }

    func testImportsLegacyJSONWithoutAbandonedKey() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let id = try XCTUnwrap(UUID(uuidString: "0DCA6C2E-C128-466D-A512-9BD0E709FDBE"))
        let marker = documents.appending(path: ".active-batch")
        // Exact two-key JSON shape written before the abandonment field was introduced.
        try Data(#"{"window":"0DCA6C2E-C128-466D-A512-9BD0E709FDBE","cleanupPending":true}"#.utf8).write(to: marker)
        XCTAssertEqual(try testStore(in: documents).load().active, .init(window: id, cleanupPending: true))
    }

    func testAgreeingLegacyMarkersStayInPlaceWithoutReopeningRetiredWindow() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents, cleanupPending: false, writeMarker: false)
        let store = testStore(in: documents)
        let legacy = documents.appending(path: ".active-batch")
        let shared = TrialFiles.evidenceDirectory(in: documents).appending(path: ".active-batch")
        let bytes = try JSONEncoder().encode(saved.record)
        try bytes.write(to: legacy)
        try bytes.write(to: shared)
        XCTAssertEqual(try store.load().active, saved.record)
        XCTAssertEqual(try store.load().active, saved.record)
        try store.save(nil, replacing: saved.record,
                       event: .init(action: .abandoned, window: saved.record.window, peripheral: saved.device))
        XCTAssertNil(try store.load().active)
        XCTAssertEqual(try Data(contentsOf: legacy), bytes)
        XCTAssertEqual(try Data(contentsOf: shared), bytes)
    }

    @MainActor
    func testPartialStatusWithoutModeCannotReleaseCleanupGate() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents)
        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents)
        trial.retryBatchCleanup(freshStatusOnly: true)
        radio.event?(.found(saved.device, "Test Pendant"))
        radio.event?(.ready)
        radio.event?(.payload(storageStatus(newest: 12, request: 1, hasAllFields: false)))
        XCTAssertEqual(trial.phase, .clearingBatch)
        XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
        radio.event?(.payload(storageStatus(newest: 12, request: 1, mode: 0, hasAllFields: false)))
        XCTAssertEqual(trial.phase, .done)
        XCTAssertEqual(radio.commands, [.status])
    }

    @MainActor
    func testRetryReportUUIDCannotResumeAbandonedWindowFromEitherEntryPoint() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents, cleanupPending: false)
        makeTrial(radio: RecordingRadio(), documents: documents).abandon(saved.record.window)
        var retry = TrialReport()
        retry.resumedFrom = saved.record.window
        retry.peripheral = saved.device.uuidString
        retry.snapshots = try [9, 12].map { try TrialStorageSnapshot(payload: storageStatus(newest: $0)) }
        retry.expected = [10, 11, 12]
        retry.commands = ["pass 1 startBatch"]
        try TrialFiles(id: retry.trial, documents: documents).save(retry)
        for launchOverride in [false, true] {
            let radio = RecordingRadio()
            let trial = makeTrial(radio: radio, documents: documents)
            if launchOverride { trial.resumeIfRequested(retry.trial.uuidString) }
            else { trial.resume(retry.trial) }
            XCTAssertEqual(trial.phase, .idle)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertTrue(trial.message.contains("active original window"))
            XCTAssertNil(try testStore(in: documents).load().active)
        }
    }

    @MainActor
    func testRecordPromptRequiresCorrelatedOffAndDurableWindowSurvivesTimeout() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let device = UUID()
        let sleeper = ManualSleeper()
        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents, sleep: { await sleeper.sleep($0) })
        trial.find()
        radio.event?(.found(device, "Test Pendant"))
        trial.choose(device)
        radio.event?(.ready)
        radio.event?(.payload(storageStatus(newest: 9)))
        XCTAssertEqual(trial.phase, .status)
        XCTAssertNil(try testStore(in: documents).load().active)
        radio.event?(.payload(storageStatus(newest: 9, request: 1, mode: 1)))
        XCTAssertEqual(trial.phase, .status)
        radio.event?(.payload(storageStatus(newest: 9, request: 1, mode: 0)))
        XCTAssertEqual(trial.phase, .record)
        let original = try XCTUnwrap(testStore(in: documents).load().active)
        XCTAssertEqual(original.peripheral, device)
        XCTAssertFalse(original.cleanupPending)
        trial.recorded()
        radio.event?(.ready)
        let deadline = try XCTUnwrap(trial.deadline)
        try await sleeper.waitUntilScheduled(15)
        await sleeper.expire(15)
        await deadline.value
        await sleeper.expireAll()
        XCTAssertEqual(radio.commands, [.status, .status])
        let relaunched = makeTrial(radio: RecordingRadio(), documents: documents)
        XCTAssertEqual(relaunched.blockedWindow, original.window)
        relaunched.abandon(original.window)
        XCTAssertEqual(relaunched.recovery, .none)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL(original.window, in: documents).path))
    }

    func testPageZeroReplayWithOmittedIndexPreservesRawEnvelope() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let files = try TrialFiles(id: UUID(), documents: documents)
        let zero = Data([16, 3, 50, 2, 8, 42])
        try files.start(pass: 1, device: UUID())
        XCTAssertThrowsError(try files.capture(Data([16, 3]), expected: [0]))
        XCTAssertEqual(try files.capture(zero, expected: [0]), .stored(complete: true))
        XCTAssertEqual(try files.capture(zero, expected: [0]), .stored(complete: true))
        XCTAssertEqual(try files.finish().map(\.index), [0])
        let contents = try XCTUnwrap(FileManager.default.enumerator(at: files.folder, includingPropertiesForKeys: nil))
        let pages = contents.compactMap { $0 as? URL }.filter { $0.pathExtension == "page" }
        XCTAssertEqual(try pages.map { try Data(contentsOf: $0) }, [zero])
    }

    @MainActor
    func testUnconfirmedBatchStopSurvivesRelaunchAndRequiresCleanup() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let device = UUID()
        let (trial, radio) = startTrial(in: documents, device: device)
        radio.event?(.payload(notification(page(10))))
        let original = try XCTUnwrap(testStore(in: documents).load().active)

        trial.abort("Operator stop")
        XCTAssertEqual(radio.commands, [.status, .status, .startBatch, .stopBatch])
        radio.event?(.wrote(.stopBatch))
        XCTAssertEqual(radio.commands.last, .status)
        XCTAssertEqual(trial.phase, .stopping)
        XCTAssertEqual(try testStore(in: documents).load().active, original)
        radio.event?(.disconnected)
        XCTAssertEqual(trial.phase, .done)
        XCTAssertEqual(try testStore(in: documents).load().active, original)
        let window = try PreviousWindow(id: original.window, data: Data(contentsOf: reportURL(original.window, in: documents)))
        XCTAssertNil(try readReport(original.window, in: documents).finished)
        XCTAssertEqual(window.expected, [10, 11, 12])
        XCTAssertEqual(try readReport(original.window, in: documents).first.map(\.index), [10])

        let nextRadio = RecordingRadio()
        let relaunched = makeTrial(radio: nextRadio, documents: documents)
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
            XCTAssertEqual(try testStore(in: documents).load().active, original)
        }
        nextRadio.event?(.payload(stopStatus(request: 2, mode: nil)))
        XCTAssertEqual(relaunched.phase, .connecting)
        nextRadio.event?(.ready)
        for rejected in [storageStatus(newest: 12), storageStatus(newest: 12, request: 2),
                         storageStatus(newest: 12, request: 3, mode: 1)] {
            nextRadio.event?(.payload(rejected))
            XCTAssertEqual(nextRadio.commands, [.stopBatch, .status, .status])
            XCTAssertEqual(relaunched.phase, .status)
        }
        nextRadio.event?(.payload(storageStatus(newest: 12, request: 3)))
        XCTAssertEqual(nextRadio.commands, [.stopBatch, .status, .status, .startBatch])
        XCTAssertEqual(try testStore(in: documents).load().active, original)
        relaunched.abort("Operator stop")
        confirmStop(radio: nextRadio)
        XCTAssertEqual(relaunched.phase, .done)
        XCTAssertEqual(try testStore(in: documents).load().active,
                       .init(window: original.window, cleanupPending: false, peripheral: device))
    }

    @MainActor
    func testPartialDownloadAndFailedReconnectKeepOriginalWindow() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let device = UUID()
        let (trial, radio) = startTrial(in: documents, device: device)
        let original = try XCTUnwrap(testStore(in: documents).load().active)
        radio.event?(.payload(notification(page(10))))
        radio.event?(.failed("Synthetic receive failure"))
        confirmStop(radio: radio)
        XCTAssertEqual(trial.phase, .done)
        let stopped = TrialFiles.Recovery(window: original.window, cleanupPending: false, peripheral: device)
        XCTAssertEqual(try testStore(in: documents).load().active, stopped)
        let partial = try readReport(original.window, in: documents)
        XCTAssertNil(partial.finished)
        XCTAssertEqual(partial.first.map(\.index), [10])

        // Beginning another pass can be interrupted before its new connection opens.
        try testStore(in: documents).save(original, replacing: stopped)
        let retryRadio = RecordingRadio()
        let retry = makeTrial(radio: retryRadio, documents: documents)
        reconnect(retry, radio: retryRadio, device: device, window: original.window)
        confirmStop(radio: retryRadio)
        retryRadio.event?(.failed("Synthetic reconnect failure"))
        XCTAssertEqual(try testStore(in: documents).load().active, stopped)
        XCTAssertEqual(try readReport(original.window, in: documents).first, partial.first)

        let finalRadio = RecordingRadio()
        let final = makeTrial(radio: finalRadio, documents: documents)
        reconnect(final, radio: finalRadio, device: device, window: original.window)
        XCTAssertEqual(finalRadio.commands, [.status])
        finalRadio.event?(.payload(storageStatus(newest: 12, request: 1)))
        XCTAssertEqual(finalRadio.commands, [.status, .startBatch])
        final.abort("End synthetic trial")
    }

    @MainActor
    func testWindowClosesOnlyWhenBothPassesMatch() async throws {
        for changed in [false, true] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let (trial, radio) = startTrial(in: documents)
            let original = try XCTUnwrap(testStore(in: documents).load().active)
            radio.event?(.payload(notification(page(10), page(11), page(12))))
            confirmStop(radio: radio)
            XCTAssertEqual(trial.phase, .connecting)
            XCTAssertEqual(try testStore(in: documents).load().active?.window, original.window)
            XCTAssertNil(try readReport(original.window, in: documents).finished)
            radio.event?(.ready)
            radio.event?(.payload(storageStatus(newest: 12, request: UInt8(radio.commands.count))))
            radio.event?(.payload(notification(page(10, sequence: changed ? 1 : 0), page(11), page(12))))
            confirmStop(radio: radio)
            XCTAssertEqual(trial.phase, .done)
            let report = try readReport(original.window, in: documents)
            XCTAssertEqual(report.first.map(\.index), [10, 11, 12])
            XCTAssertEqual(report.second.map(\.index), report.first.map(\.index))
            XCTAssertEqual(report.finished != nil, !changed)
            XCTAssertEqual(try testStore(in: documents).load().active?.window, changed ? original.window : nil)
        }
    }

    @MainActor
    func testExplicitAbandonPreservesEvidenceAndOutstandingCleanup() async throws {
        for cleanupPending in [true, false] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let saved = try savedWindow(in: documents, cleanupPending: cleanupPending)
            let radio = RecordingRadio()
            let trial = makeTrial(radio: radio, documents: documents)
            trial.abandon(UUID())
            XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
            trial.abandon(saved.record.window)
            XCTAssertTrue(radio.commands.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: saved.report.path))
            if cleanupPending {
                XCTAssertEqual(try testStore(in: documents).load().active,
                               .init(window: saved.record.window, cleanupPending: true, abandoned: true, peripheral: saved.device))
                trial.find()
                XCTAssertEqual(trial.phase, .idle)
                trial.retryBatchCleanup()
                radio.event?(.found(saved.device, "Test Pendant"))
                radio.event?(.ready)
                XCTAssertEqual(radio.commands, [.stopBatch])
                confirmStop(radio: radio)
                XCTAssertEqual(radio.commands, [.stopBatch, .status])
                XCTAssertEqual(trial.phase, .done)
            }
            XCTAssertNil(try testStore(in: documents).load().active)
            XCTAssertTrue(FileManager.default.fileExists(atPath: saved.report.path))
        }
    }

    @MainActor
    func testLockedMarkerAndReportBlockNewBatchesUntilRecoveryCanBeRead() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents)
        let marker = testStore(in: documents).marker
        let markerBytes = try Data(contentsOf: marker)
        for lockedFile in [marker, saved.report] {
            var locked = true
            let radio = RecordingRadio()
            let trial = makeTrial(radio: radio, documents: documents, readRecovery: { url in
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
            trial.findRecoveryRecorder()
            trial.retryBatchCleanup()
            trial.retryBatchCleanup(freshStatusOnly: true)
            XCTAssertEqual(trial.phase, .idle)
            XCTAssertTrue(trial.message.contains("New batches are blocked"))
            XCTAssertTrue(radio.lookups.isEmpty)
            locked = false
            trial.reloadRecovery() // Same entry point as the protected-data notification.
            XCTAssertEqual(trial.recovery, .available(saved.record.window, abandoned: false))
            XCTAssertEqual(try Data(contentsOf: marker), markerBytes)
        }
    }

    @MainActor
    func testInvalidLegacyMarkerBlocksNewBatches() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let marker = documents.appending(path: ".active-batch")
        let bad = Data([255, 0, 1])
        try bad.write(to: marker)
        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents)
        trial.find()
        guard case .ownerReview = trial.recovery else { return XCTFail("Expected owner review for corrupt marker") }
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(try Data(contentsOf: marker), bad)
    }

    @MainActor
    func testIdleObservationAfterTimeoutAllowsAbandonmentButKeepsBatchGate() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents)
        let sleeper = ManualSleeper()
        let retryRadio = RecordingRadio()
        let retry = makeTrial(radio: retryRadio, documents: documents, sleep: { await sleeper.sleep($0) })
        reconnect(retry, radio: retryRadio, device: saved.device, window: saved.record.window)
        retryRadio.event?(.wrote(.stopBatch))
        XCTAssertEqual(retryRadio.commands, [.stopBatch, .status])
        let deadline = try XCTUnwrap(retry.deadline)
        try await sleeper.waitUntilScheduled(10)
        await sleeper.expire(10)
        await deadline.value
        XCTAssertEqual(retry.phase, .done)
        XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
        XCTAssertTrue(try recoveryEvents(in: documents).isEmpty)
        await sleeper.expireAll()

        let radio = RecordingRadio()
        let relaunched = makeTrial(radio: radio, documents: documents)
        relaunched.find()
        relaunched.confirmRecorderIdle(window: saved.record.window, peripheral: UUID())
        relaunched.confirmRecorderIdle(window: UUID(), peripheral: saved.device)
        XCTAssertTrue(radio.commands.isEmpty)
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertEqual(try testStore(in: documents).load().active, saved.record)

        relaunched.confirmRecorderIdle(window: saved.record.window, peripheral: saved.device)
        XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
        let evidence = try XCTUnwrap(recoveryEvents(in: documents).first)
        XCTAssertEqual(evidence.action, .operatorObservedIdle)
        XCTAssertEqual(evidence.peripheral, saved.device)
        XCTAssertEqual(evidence.window, saved.record.window)
        XCTAssertNil(evidence.requestID)
        relaunched.abandon(saved.record.window)
        let afterAbandonment = makeTrial(radio: radio, documents: documents)
        afterAbandonment.find()
        afterAbandonment.resume(saved.record.window)
        XCTAssertEqual(afterAbandonment.pendingCleanup, saved.record.window)
        XCTAssertEqual(afterAbandonment.phase, .idle)
        XCTAssertTrue(afterAbandonment.message.contains("fresh status request"))
        XCTAssertTrue(radio.lookups.isEmpty)
        XCTAssertTrue(radio.commands.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.report.path))
    }

    @MainActor
    func testFreshStatusProbeRequiresCorrelatedOffAndSendsOnlyStatus() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents)
        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents)
        trial.retryBatchCleanup(freshStatusOnly: true)
        XCTAssertEqual(radio.lookups, [saved.device])
        radio.event?(.found(saved.device, "Test Pendant"))
        radio.event?(.ready)
        XCTAssertEqual(radio.commands, [.status])
        for reply in [stopStatus(request: nil), stopStatus(request: 2, mode: nil), stopStatus(request: 1, mode: 1), wrongStatusShape(request: 1)] {
            radio.event?(.payload(reply))
            XCTAssertEqual(trial.phase, .clearingBatch)
            XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
        }
        radio.event?(.payload(stopStatus(request: 1, mode: nil)))
        XCTAssertEqual(trial.phase, .done)
        XCTAssertEqual(radio.commands, [.status])
        XCTAssertEqual(try testStore(in: documents).load().active?.cleanupPending, false)
        let evidence = try XCTUnwrap(recoveryEvents(in: documents).first)
        XCTAssertEqual(evidence.action, .correlatedFreshStatus)
        XCTAssertEqual(evidence.requestID, 1)
    }

    @MainActor
    func testUnverifiableReportsAllowCleanupThenLoggedAbandonment() async throws {
        for kind in ["legacy range", "missing", "corrupt"] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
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
            let trial = makeTrial(radio: radio, documents: documents)
            XCTAssertEqual(trial.recovery, .blocked)
            XCTAssertEqual(trial.blockedWindow, saved.record.window)
            trial.find()
            trial.resume(saved.record.window)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertEqual(try testStore(in: documents).load().active, saved.record)

            if kind == "legacy range" {
                XCTAssertEqual(trial.recoveryPeripheral, saved.device)
            } else {
                trial.retryBatchCleanup()
                XCTAssertTrue(radio.lookups.isEmpty)
                trial.findRecoveryRecorder()
                trial.recoverRecorder(saved.device)
                XCTAssertNil(try testStore(in: documents).load().active?.peripheral)
                radio.event?(.found(saved.device, "Test Pendant"))
                trial.recoverRecorder(saved.device)
                XCTAssertEqual(try testStore(in: documents).load().active?.peripheral, saved.device)
                XCTAssertTrue(radio.commands.isEmpty)
            }
            trial.retryBatchCleanup()
            XCTAssertEqual(radio.lookups.last, saved.device)
            radio.event?(.found(saved.device, "Test Pendant"))
            radio.event?(.ready)
            confirmStop(radio: radio)
            XCTAssertEqual(radio.commands, [.stopBatch, .status])
            XCTAssertEqual(trial.phase, .done)

            let relaunched = makeTrial(radio: RecordingRadio(), documents: documents)
            XCTAssertEqual(relaunched.recovery, .blocked)
            XCTAssertNil(relaunched.pendingCleanup)
            let beforeAbandonment = try XCTUnwrap(testStore(in: documents).load().active)
            relaunched.abandon(saved.record.window)
            XCTAssertEqual(relaunched.recovery, .none)
            let journal = try testStore(in: documents).load()
            XCTAssertNil(journal.active)
            var retired = beforeAbandonment
            retired.abandoned = true
            XCTAssertEqual(journal.abandoned, [retired])
            XCTAssertEqual(try Data(contentsOf: archive), raw)
            XCTAssertEqual(try? Data(contentsOf: saved.report), originalReport)
            let events = try recoveryEvents(in: documents)
            XCTAssertEqual(Set(events.map(\.action)),
                           kind == "legacy range" ? [.correlatedStopStatus, .abandoned] : [.recoveredRecorder, .correlatedStopStatus, .abandoned])
            let stop = try XCTUnwrap(events.first { $0.action == .correlatedStopStatus })
            XCTAssertEqual(stop.requestID, 2)
            XCTAssertEqual(stop.peripheral, saved.device)
        }
    }

    @MainActor
    func testLegacyRecoveryImportsMarkerAndReadsReportAndArchiveInPlace() async throws {
        for markerInDocuments in [false, true] {
            for folderAlreadyMoved in [false, true] {
                let documents = try testDocuments()
                defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
                let saved = try savedWindow(in: documents, writeMarker: false)
                let root = TrialFiles.evidenceDirectory(in: documents)
                let folder = saved.report.deletingLastPathComponent()
                let legacyFolder = documents.appending(path: folder.lastPathComponent)
                let legacyMarker = (markerInDocuments ? documents : root).appending(path: ".active-batch")
                let reportBytes = try Data(contentsOf: saved.report)
                let markerBytes = markerInDocuments ? Data(saved.record.window.uuidString.utf8) : try JSONEncoder().encode(saved.record)
                try markerBytes.write(to: legacyMarker)
                let raw = page(10)
                try raw.write(to: folder.appending(path: "archive.page"))
                if !folderAlreadyMoved { try FileManager.default.moveItem(at: folder, to: legacyFolder) }

                let trial = makeTrial(radio: RecordingRadio(), documents: documents)
                let store = testStore(in: documents)
                XCTAssertEqual(trial.recovery, .available(saved.record.window, abandoned: false))
                XCTAssertEqual(try store.load().active, saved.record)
                XCTAssertEqual(try Data(contentsOf: store.export), try Data(contentsOf: store.marker))
                let retained = folderAlreadyMoved ? folder : legacyFolder
                XCTAssertEqual(try Data(contentsOf: retained.appending(path: "report.json")), reportBytes)
                XCTAssertEqual(try Data(contentsOf: retained.appending(path: "archive.page")), raw)
                XCTAssertEqual(try Data(contentsOf: legacyMarker), markerBytes)
                #if os(iOS)
                XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
                XCTAssertEqual(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.marker.path)[.protectionKey] as? FileProtectionType, .complete)
                #endif
            }
        }
    }

    @MainActor
    func testDeletingSharedEvidenceKeepsPrivateBatchGate() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let saved = try savedWindow(in: documents, includeRecorder: true)
        let store = testStore(in: documents)
        let evidence = TrialFiles.evidenceDirectory(in: documents)
        XCTAssertEqual(try Data(contentsOf: store.marker), try Data(contentsOf: store.export))
        try FileManager.default.removeItem(at: evidence)

        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents)
        XCTAssertEqual(trial.recovery, .blocked)
        XCTAssertEqual(trial.pendingCleanup, saved.record.window)
        XCTAssertEqual(trial.recoveryPeripheral, saved.device)
        XCTAssertEqual(try store.load().active, saved.record)
        XCTAssertEqual(try Data(contentsOf: store.marker), try Data(contentsOf: store.export))
        trial.abandon(saved.record.window)
        trial.find()
        XCTAssertEqual(trial.pendingCleanup, saved.record.window)
        XCTAssertEqual(trial.recovery, .available(saved.record.window, abandoned: true))
        XCTAssertTrue(radio.lookups.isEmpty)
        trial.retryBatchCleanup(freshStatusOnly: true)
        radio.event?(.found(saved.device, "Test Pendant"))
        radio.event?(.ready)
        radio.event?(.payload(stopStatus(request: 1, mode: nil)))
        XCTAssertEqual(radio.commands, [.status])
        XCTAssertNil(try store.load().active)
    }

    @MainActor
    func testAbandonmentBlocksExplicitAndLaunchOverrideResumeAfterRelaunch() async throws {
        for pending in [false, true] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let saved = try savedWindow(in: documents, cleanupPending: pending)
            let trial = makeTrial(radio: RecordingRadio(), documents: documents)
            trial.abandon(saved.record.window)
            let radio = RecordingRadio()
            let relaunched = makeTrial(radio: radio, documents: documents)
            relaunched.resume(saved.record.window)
            relaunched.resumeIfRequested(saved.record.window.uuidString)
            XCTAssertEqual(relaunched.phase, .idle)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertTrue(radio.commands.isEmpty)
            XCTAssertEqual(relaunched.pendingCleanup, pending ? saved.record.window : nil)
        }
    }

    @MainActor
    func testRecoveryJournalCommitsStateAndEventTogetherAtEveryWriteBoundary() async throws {
        typealias Store = TrialFiles.RecoveryStore
        for boundary: Store.Step in [.recordWritten, .recordSynced, .recordRenamed, .recordDirectorySynced] {
            for action: TrialFiles.RecoveryAction in [.correlatedFreshStatus, .operatorObservedIdle, .abandoned, .recoveredRecorder] {
                let documents = try testDocuments()
                defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
                let saved = try savedWindow(in: documents)
                var store = testStore(in: documents)
                var next = saved.record
                switch action {
                case .correlatedFreshStatus: next.cleanupPending = false
                case .abandoned: next.abandoned = true
                case .recoveredRecorder: next.peripheral = saved.device
                default: break
                }
                let event = TrialFiles.RecoveryEvent(action: action, window: next.window, peripheral: saved.device,
                                                     requestID: action == .correlatedFreshStatus ? 7 : nil)
                store.checkpoint = { if $0 == boundary { throw CoreError.storageFailure } }
                XCTAssertThrowsError(try store.save(next, replacing: saved.record, event: event))

                let relaunched = makeTrial(radio: RecordingRadio(), documents: documents)
                let reloaded = try testStore(in: documents).load()
                let committed = boundary == .recordRenamed || boundary == .recordDirectorySynced
                XCTAssertEqual(reloaded.active, committed ? next : saved.record)
                XCTAssertEqual(reloaded.events.map(\.action), committed ? [action] : [])
                XCTAssertEqual(reloaded.hasAbandoned(next.window), committed && action == .abandoned)
                XCTAssertEqual(relaunched.pendingCleanup, reloaded.active?.cleanupPending == true ? next.window : nil)
                XCTAssertEqual(try recoveryEvents(in: documents).map(\.action), reloaded.events.map(\.action))
            }
        }
    }

    @MainActor
    func testBatchStartWaitsForDurablePendingMarker() async throws {
        for boundary: TrialFiles.RecoveryStore.Step in [.recordWritten, .recordSynced, .recordRenamed, .recordDirectorySynced] {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let saved = try savedWindow(in: documents, cleanupPending: false, includeRecorder: true)
            let radio = RecordingRadio()
            let trial = TrialSession(radio: radio, documents: documents, applicationSupport: testStore(in: documents).applicationSupport,
                                     recoveryCheckpoint: { if $0 == boundary { throw CoreError.storageFailure } })
            reconnect(trial, radio: radio, device: saved.device, window: saved.record.window)
            radio.event?(.payload(storageStatus(newest: 12, request: 1)))
            XCTAssertEqual(trial.phase, .done)
            XCTAssertEqual(radio.commands, [.status])

            let relaunched = makeTrial(radio: RecordingRadio(), documents: documents)
            let committed = boundary == .recordRenamed || boundary == .recordDirectorySynced
            XCTAssertEqual(relaunched.pendingCleanup, committed ? saved.record.window : nil)
        }
    }

    @MainActor
    func testLegacyImportIsReplayableAtEveryJournalWriteBoundary() async throws {
        for boundary in TrialFiles.RecoveryStore.Step.allCases {
            let documents = try testDocuments()
            defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
            let saved = try savedWindow(in: documents, writeMarker: false, includeRecorder: true)
            let legacyMarker = documents.appending(path: ".active-batch")
            try JSONEncoder().encode(saved.record).write(to: legacyMarker)
            let folder = saved.report.deletingLastPathComponent()
            try page(10).write(to: folder.appending(path: "preserved.page"))
            let legacyFolder = documents.appending(path: folder.lastPathComponent)
            try FileManager.default.moveItem(at: folder, to: legacyFolder)
            var store = testStore(in: documents)
            store.checkpoint = { if $0 == boundary { throw CoreError.storageFailure } }
            XCTAssertThrowsError(try store.load(), "Did not reach \(boundary)")

            let radio = RecordingRadio()
            let relaunched = makeTrial(radio: radio, documents: documents)
            relaunched.find()
            XCTAssertEqual(relaunched.pendingCleanup, saved.record.window)
            XCTAssertTrue(radio.lookups.isEmpty)
            XCTAssertEqual(try Data(contentsOf: legacyFolder.appending(path: "preserved.page")), page(10))
            XCTAssertEqual(try testStore(in: documents).load().active, saved.record)
            XCTAssertTrue(FileManager.default.fileExists(atPath: legacyMarker.path))
        }
    }

    @MainActor
    func testMalformedEnvelopeAndConflictDoNotSkipLaterPages() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let (trial, radio) = startTrial(in: documents)
        let original = try XCTUnwrap(testStore(in: documents).load().active)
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
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let (trial, radio) = startTrial(in: documents)
        let original = try XCTUnwrap(testStore(in: documents).load().active)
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
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let (trial, radio) = startTrial(in: documents, oldestAfterRecording: 11, expectBatch: false)
        XCTAssertEqual(trial.phase, .done)
        XCTAssertTrue(trial.message.contains("oldest page changed from 10 to 11"))
        XCTAssertEqual(radio.commands, [.status, .status])
        XCTAssertNotNil(try testStore(in: documents).load().active)
    }

    @MainActor
    func testExpiredTimerCannotAbortReplacementPhase() async throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
        let device = UUID()
        let sleeper = ManualSleeper()
        let radio = RecordingRadio()
        let trial = makeTrial(radio: radio, documents: documents, sleep: { await sleeper.sleep($0) })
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
        var report = TrialReport()
        report.peripheral = UUID().uuidString
        func snapshot(newest: UInt8) throws -> TrialStorageSnapshot {
            try TrialStorageSnapshot(payload: Data([42, 12, 42, 10, 8, 10, 16, newest, 24, 3, 32, 8, 40, 20]))
        }
        report.snapshots = try [snapshot(newest: 9)]
        report.expected = [10, 11, 12]
        let encoder = JSONEncoder()
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, data: encoder.encode(report)))
        try report.snapshots.append(snapshot(newest: 12))
        let prior = try PreviousWindow(id: report.trial, data: encoder.encode(report))
        XCTAssertEqual(prior.expected, report.expected)
        report.expected = [10, 12]
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, data: encoder.encode(report)))
        report.expected = [10, 11, 12]
        report.resumedFrom = UUID()
        XCTAssertThrowsError(try PreviousWindow(id: report.trial, data: encoder.encode(report)))
    }

    func testCompleteIndependentArchivesAndChangedEnvelope() throws {
        let documents = try testDocuments()
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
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
        defer { try? FileManager.default.removeItem(at: documents.deletingLastPathComponent()) }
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
    let root = FileManager.default.temporaryDirectory.appending(path: "PendantTrial-" + UUID().uuidString)
    let documents = root.appending(path: "Documents")
    try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    return documents
}

private func testStore(in documents: URL) -> TrialFiles.RecoveryStore {
    let support = documents.deletingLastPathComponent().appending(path: "Application Support")
    return .init(documents: documents, applicationSupport: support)
}

@MainActor
private func makeTrial(radio: RecordingRadio, documents: URL,
                       readRecovery: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
                       sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) -> TrialSession {
    TrialSession(radio: radio, documents: documents, applicationSupport: testStore(in: documents).applicationSupport,
                 readRecovery: readRecovery, sleep: sleep)
}

private func storageStatus(oldest: UInt8 = 10, newest: UInt8, request: UInt8? = nil, mode: UInt8? = nil,
                           hasAllFields: Bool? = true) -> Data {
    var content = Data([42, 10, 8, oldest, 16, newest, 24, 3, 32, 8, 40, 20])
    if let mode { content.append(contentsOf: [48, mode]) }
    if let hasAllFields { content.append(contentsOf: [64, hasAllFields ? 1 : 0]) }
    return Data([42, UInt8(content.count)]) + content + statusResponse(request)
}

private func statusResponse(_ request: UInt8?, error: Bool = false) -> Data {
    guard let request else { return Data() }
    return error ? Data([50, 4, 8, request, 18, 0]) : Data([50, 2, 8, request])
}

private func stopStatus(request: UInt8?, mode: UInt8? = 0, error: Bool = false) -> Data {
    guard let mode else { return storageStatus(newest: 12, request: request) }
    return Data([42, 2, 48, mode]) + statusResponse(request, error: error)
}

private func wrongStatusShape(request: UInt8) -> Data {
    // DeviceStatus field 5 is a message. Its StorageState field 1 is a varint.
    Data([42, 4, 42, 2, 10, 0]) + statusResponse(request)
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
    let trial = makeTrial(radio: radio, documents: documents)
    trial.find()
    radio.event?(.found(device, "Test Pendant"))
    trial.choose(device)
    radio.event?(.ready)
    radio.event?(.payload(storageStatus(newest: 9, request: 1)))
    XCTAssertEqual(trial.phase, .record)
    trial.recorded()
    radio.event?(.ready)
    radio.event?(.payload(storageStatus(oldest: oldestAfterRecording, newest: 12, request: UInt8(radio.commands.count))))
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
    let exported = try Data(contentsOf: testStore(in: documents).export)
    return try JSONDecoder().decode(TrialFiles.RecoveryJournal.self, from: exported).events
}

private func readReport(_ id: UUID, in documents: URL) throws -> ReadReport {
    try JSONDecoder().decode(ReadReport.self, from: Data(contentsOf: reportURL(id, in: documents)))
}

private func savedWindow(in documents: URL, cleanupPending: Bool = true, writeMarker: Bool = true,
                         includeRecorder: Bool = false) throws
-> (record: TrialFiles.Recovery, device: UUID, report: URL) {
    var report = TrialReport()
    let device = UUID()
    report.peripheral = device.uuidString
    report.snapshots = try [9, 12].map { try TrialStorageSnapshot(payload: storageStatus(newest: $0)) }
    report.expected = [10, 11, 12]
    report.commands = ["pass 1 startBatch"]
    let files = try TrialFiles(id: report.trial, documents: documents)
    try files.save(report)
    let recovery = TrialFiles.Recovery(window: report.trial, cleanupPending: cleanupPending,
                                       peripheral: includeRecorder ? device : nil)
    if writeMarker { try testStore(in: documents).save(recovery, replacing: nil) }
    return (recovery, device, reportURL(report.trial, in: documents))
}
