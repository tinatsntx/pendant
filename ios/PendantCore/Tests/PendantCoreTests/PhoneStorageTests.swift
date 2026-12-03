import Foundation
import XCTest
@_spi(KeeperStorageFreeing) @testable import PendantCore
#if os(Linux)
import Glibc
#endif

private func assertNilValue<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNil(value, file: file, line: line)
}

private func requiredPlan(_ value: StorageFreeingCoordinator.Plan?, file: StaticString = #filePath,
                          line: UInt = #line) throws -> StorageFreeingCoordinator.Plan {
    try XCTUnwrap(value, file: file, line: line)
}

private final class PhoneRig {
    let directory: URL
    let archive: Archive
    let backup: URL?
    let scope: PageScope
    let connection = UUID()
    let newest: UInt32
    let policy: PhoneStoragePolicy
    var elapsed: TimeInterval = 0
    var wallJump: TimeInterval = 0
    var request: UInt32 = 100
    var writes = 0
    var notices: [String] = []
    var backupAllowed = true
    var decodeAllowed = true
    var coordinator: StorageFreeingCoordinator!
    var root: URL { archive.root }
    let ownsDirectory: Bool

    @MainActor init(directory explicit: URL? = nil, newest: UInt32 = 13, margin: UInt32 = 2, secondCopy: Bool = false,
         omit: UInt32? = nil, load: Bool = false) throws {
        directory = explicit ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        ownsDirectory = explicit == nil
        scope = try PageScope(device: "synthetic", session: 7, epoch: "keeper")
        self.newest = newest
        policy = PhoneStoragePolicy(margin: margin)
        backup = secondCopy ? directory.appending(path: "backup") : nil
        if let backup { try LocalFiles.directory(backup) }
        archive = try Archive(root: directory.appending(path: "archive"), backupRoot: backup)
        coordinator = try StorageFreeingCoordinator(archive: archive, policy: policy, verifyAudio: { [unowned self] _ in decodeAllowed },
            prepareBackup: { [unowned self] in if !backupAllowed { throw CoreError.storageFailure } },
            notify: { [unowned self] in notices.append($0) },
            date: { [unowned self] in Date(timeIntervalSince1970: 1_700_000_000 + elapsed + wallJump) },
            uptime: { [unowned self] in 1_000 + elapsed })
        if !load {
            for index in 10...newest where index != omit {
                try archive.capture(storageBuffer: synthetic(index), scope: scope, index: index, day: "2026-12-02")
            }
        }
    }

    deinit {
        archive.close()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func status(oldest: UInt32 = 10, newest upper: UInt32? = nil, scope other: PageScope? = nil,
                connection id: UUID? = nil, freeDelta: UInt64 = 0) throws -> StorageFreeingStatus {
        request += 1
        let high = upper ?? newest
        let free = 1_024 - UInt64(high - oldest + 1) + freeDelta
        let storage = Wire.integer(1, UInt64(oldest)) + Wire.integer(2, UInt64(high)) + Wire.integer(3, 7)
            + Wire.integer(4, free) + Wire.integer(5, 1_024)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, UInt64(request)))
        return try StorageFreeingStatus(payload: reply, scope: other ?? scope, connection: id ?? connection, requestID: request)
    }

    func batch(oldest: UInt32 = 10, pages: [UInt32]? = nil) throws -> StorageFreeingBatch {
        var batch = StorageFreeingBatch(scope: scope, connection: connection)
        for index in pages ?? Array(oldest...newest) { batch.receive(Wire.bytes(2, synthetic(index))) }
        try batch.finish(status(oldest: oldest))
        return batch
    }

    @MainActor func plan() async throws -> StorageFreeingCoordinator.Plan {
        elapsed = 0
        assertNilValue(try await coordinator.planAfterSync(batch(), supervisedTrial: true))
        elapsed = 86_400
        return try requiredPlan(try await coordinator.planAfterSync(batch(), supervisedTrial: true))
    }

    @MainActor func submit(_ token: AckBoundary.Token, _ status: StorageFreeingStatus) throws {
        try CommandPolicy.ack(token, scope: scope, connection: connection, index: 1) { bytes in
            let command = Wire.bytes(7, Wire.integer(1, UInt64(token.upTo))) + Wire.bytes(30, Wire.integer(1, 1) + Wire.integer(2, 0))
            let expected = Wire.integer(1, 1) + Wire.integer(2, 0) + Wire.integer(3, 1) + Wire.bytes(4, command)
            XCTAssertEqual(bytes, expected)
            if token.upTo == 11 { XCTAssertEqual(bytes, hex("080110001801220b3a02080bf2010408011000")) }
            try localFloor(token.upTo + 1)
            writes += 1
        }
    }

    func localFloor(_ floor: UInt32) throws {
        try LocalFiles().writeOnce(Data(String(floor).utf8), to: directory.appending(path: "flash-oldest-\(floor)"))
    }

    @MainActor func finish(_ plan: StorageFreeingCoordinator.Plan,
                observe: StorageFreeingCoordinator.ObserveBatch? = nil) async throws {
        try await coordinator.perform(plan, readStatus: { [self] in try status(oldest: writes == 0 ? 10 : plan.upTo + 1) },
            write: { [self] in try submit($0, $1) }, observeBatch: observe ?? { [self] after in try batch(oldest: after.state.oldest) })
    }
}

/// Synthetic iCloud Drive. Every staged page is immediately current and uploaded.
private final class PhoneDrive: ArchiveCloudStore, @unchecked Sendable {
    var available = true
    private var pages: [String: (Data, Data)] = [:]
    func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) {
        if pages[entry.rawPath] == nil { pages[entry.rawPath] = (bytes, manifest) }
    }
    func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
        let page = try XCTUnwrap(pages[entry.rawPath])
        try body(page.0, page.1, { true })
    }
    func contentsOrRequestDownload(for entry: LedgerEntry) -> Data? { pages[entry.rawPath]?.0 }
    func evictCachedPage(for entry: LedgerEntry) {}
}

@MainActor
final class PhoneStorageTests: XCTestCase, @unchecked Sendable {
    func testQualificationFollowsRecorderAndEpochAcrossRecordingSessions() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan())
        let nextSession = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: nextSession))
        let otherEpoch = try PageScope(device: r.scope.device, session: 7, epoch: "next")
        let otherDevice = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        for scope in [otherEpoch, otherDevice] {
            XCTAssertFalse(r.coordinator.qualified(for: scope))
            XCTAssertFalse(r.coordinator.automaticEnabled(for: scope))
            XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: scope.device, epoch: scope.epoch))
        }
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
    }

    func testInterruptedAgeReplacementStartsFreshDayAtNextVerification() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory)
            _ = try await r.plan()
            let ages = r.root.appending(path: "storage-freeing/ages/" + r.scope.directoryName)
            // Even a complete, mature stamp in an unpublished temporary grants no age.
            let old = try Data(contentsOf: ages.appending(path: "10.json"))
            try old.write(to: ages.appending(path: ".pending-" + UUID().uuidString))
            try Data("{".utf8).write(to: ages.appending(path: ".pending-" + UUID().uuidString))
        }
        do {
            let r = try PhoneRig(directory: directory, load: true)
            try r.archive.requirePhoneArchiveHealthy()
            r.elapsed = 3 * 86_400
            assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        }
        let r = try PhoneRig(directory: directory, load: true)
        r.elapsed = 4 * 86_400 - 1
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed += 1
        let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        try await r.finish(plan)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        XCTAssertEqual(r.writes, 1)
    }

    func testInterruptedFreeingJournalKeepsCommittedIntentAndRequiresFreshTrial() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory, newest: 46)
            let plan = try await r.plan()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    guard r.writes == 0 else { throw CoreError.storageFailure }
                    return try r.status()
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in XCTFail(); return try r.batch() })
                XCTFail("Expected interrupted confirmation")
            } catch CoreError.storageFailure {}
            XCTAssertEqual(r.writes, 1)
            XCTAssertTrue(r.coordinator.needsReconciliation)
            let journal = r.root.appending(path: "storage-freeing")
            try Data(contentsOf: journal.appending(path: "owner-trial.permit"))
                .write(to: journal.appending(path: ".pending-" + UUID().uuidString))
        }
        let r = try PhoneRig(directory: directory, newest: 46, load: true)
        r.elapsed = 86_400
        try r.archive.requirePhoneArchiveHealthy()
        XCTAssertTrue(r.coordinator.needsReconciliation)
        try await r.coordinator.reconcile(readStatus: { try r.status(oldest: 42) },
                                           observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertEqual(r.writes, 0)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 42)))
        let fresh = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: 42), supervisedTrial: true))
        XCTAssertTrue(fresh.trial)
    }

    func testUnpublishedReceiptAndWindowWitnessAreDiscarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folders = ["receipts", "windows/" + UUID().uuidString]
        do {
            let r = try PhoneRig(directory: directory)
            _ = try await r.plan()
            for folder in folders {
                let parent = r.root.appending(path: folder)
                try LocalFiles.directory(parent)
                try Data("{".utf8).write(to: parent.appending(path: ".pending-" + UUID().uuidString))
            }
        }
        let r = try PhoneRig(directory: directory, load: true)
        for folder in folders {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.root.appending(path: folder).path), [])
        }
        try r.archive.requirePhoneArchiveHealthy()
        r.elapsed = 86_400
        try await r.finish(requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true)))
        XCTAssertEqual(r.writes, 1)
    }

    func testInterruptedRecordingOrLedgerWritesStillPreserveBytesAndBlockTrial() async throws {
        for folder in ["raw/2026-12-02", "ledger", "ledger/locations", "storage-freeing/ages/unknown"] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let bytes = synthetic(10)
            do {
                let r = try PhoneRig(directory: directory)
                _ = try await r.plan()
                var parent = r.root.appending(path: folder)
                if folder == "ledger/locations" || folder.hasPrefix("raw/") {
                    parent.append(path: r.scope.directoryName)
                }
                try LocalFiles.directory(parent)
                try bytes.write(to: parent.appending(path: ".pending-" + UUID().uuidString))
            }
            let r = try PhoneRig(directory: directory, load: true)
            r.elapsed = 86_400
            let saved = try FileManager.default.contentsOfDirectory(at: r.root.appending(path: "recovery/pending"),
                                                                    includingPropertiesForKeys: nil)
            XCTAssertEqual(saved.count, 1, folder)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.first)), bytes, folder)
            do {
                _ = try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true)
                XCTFail("Interrupted write allowed freeing in \(folder)")
            } catch StorageFreeingError.evidence {}
            XCTAssertEqual(r.writes, 0, folder)
        }
    }

    func testAgeFloorMarginTrialCapAndLegacyReadback() async throws {
        let r = try PhoneRig(newest: 109, margin: 64)
        XCTAssertEqual(PhoneStoragePolicy(minimumAge: 0).minimumAge, 21_600)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch()))
        r.elapsed = 86_340
        r.wallJump = 172_800
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.wallJump = 0
        r.elapsed = 86_400
        assertNilValue(try await r.coordinator.planAfterSync(r.batch()))
        let trial = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        XCTAssertEqual(trial.upTo, 41) // exactly 32, keeping 68 newer
        try await r.finish(trial)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        let automatic = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: 42)))
        XCTAssertEqual(automatic.upTo, 45) // retain newest 64
        var reads = 0
        try await r.coordinator.perform(automatic, readStatus: {
            reads += 1
            return try r.status(oldest: reads == 1 ? 42 : 46)
        }, write: { token, status in try r.submit(token, status) }, observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
        XCTAssertEqual(r.writes, 2)
        XCTAssertFalse(r.coordinator.needsReconciliation)
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 42)); XCTFail("Unsafe batch accepted") } catch {}
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
    }

    func testGapsEvidenceFailedDecodeIdentityAndSecondCopyBlock() async throws {
        let gap = try PhoneRig(omit: 11)
        do { _ = try await gap.coordinator.planAfterSync(gap.batch(), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        let bad = try PhoneRig()
        bad.decodeAllowed = false
        do { _ = try await bad.coordinator.planAfterSync(bad.batch(), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        for folder in ["conflicts", "unverified", "recovery/pending"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            try LocalFiles().writeOnce(Data([1]), to: r.root.appending(path: folder + "/bytes"))
            do { try await r.finish(plan); XCTFail("evidence allowed a write") } catch {}
            XCTAssertEqual(r.writes, 0)
        }
        let copy = try PhoneRig(secondCopy: true)
        let plan = try await copy.plan()
        let file = try XCTUnwrap(copy.archive.entries.first).rawPath
        try Data([1]).write(to: XCTUnwrap(copy.backup).appending(path: file))
        do { try await copy.finish(plan); XCTFail("damaged copy allowed a write") } catch {}
        XCTAssertEqual(copy.writes, 0)
        XCTAssertEqual(copy.archive.state, .faulted(.integrity))
    }

    func testReservedConnectionAcceptsOnlyControlEnvelopes() async {
        XCTAssertTrue(StorageFreeingStatus.isControlEnvelope(Wire.bytes(6, Wire.integer(1, 20))))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Data()))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.integer(5, 1)))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.bytes(6, Data([0xff]))))
        XCTAssertFalse(StorageFreeingStatus.isControlEnvelope(Wire.bytes(2, synthetic(1))))
    }

    func testPoisonedOrIncompleteBatchCannotEstablishEligibility() async throws {
        let r = try PhoneRig()
        let encrypted = Wire.bytes(13, Data(repeating: 0xa1, count: 100))
        let unknown = Wire.bytes(17, Data([1]))
        let cases = [
            Data([0xff]), Wire.integer(2, 7),
            Wire.bytes(2, synthetic(10, session: 42)),
            Wire.bytes(2, synthetic(10) + unknown),
            Wire.bytes(2, Wire.integer(2, 7) + Wire.integer(5, 10) +
                       Wire.bytes(6, Wire.integer(1, 100) + Wire.bytes(3, Wire.bytes(2, encrypted))))
        ]
        for payload in cases {
            var batch = StorageFreeingBatch(scope: r.scope, connection: r.connection)
            batch.receive(Wire.bytes(2, synthetic(10)))
            batch.receive(payload)
            XCTAssertThrowsError(try batch.finish(r.status()))
            do { _ = try await r.coordinator.planAfterSync(batch, supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        }
        do { _ = try await r.coordinator.planAfterSync(r.batch(pages: [10, 11, 13]), supervisedTrial: true); XCTFail("Unsafe batch accepted") } catch {}
        XCTAssertEqual(r.writes, 0)
    }

    func testAmbiguousSubmissionAndReconciliationCannotClearAnomalyLock() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        do {
            try await r.coordinator.perform(plan, readStatus: { try r.status() }, write: {
                try r.submit($0, $1)
                throw CoreError.storageFailure
            }, observeBatch: { _ in try r.batch() })
            XCTFail("ambiguous submission")
        } catch {}
        XCTAssertTrue(r.coordinator.needsReconciliation)
        try await r.coordinator.reconcile(readStatus: { try r.status(oldest: 12) }, observeBatch: { _ in try r.batch(oldest: 12) })
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        XCTAssertEqual(r.writes, 1)
    }

    func testRestoredPageStartsNewAgeAndArchiveFaultBlocksIssuedPlan() async throws {
        let r = try PhoneRig()
        _ = try await r.plan()
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 10))
        try FileManager.default.removeItem(at: r.root.appending(path: entry.rawPath))
        try r.archive.verifyOrRestorePrimary(synthetic(10), for: entry)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        r.elapsed += 86_400
        let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(), supervisedTrial: true))
        XCTAssertThrowsError(try r.archive.capture(storageBuffer: Data([3]), scope: r.scope, index: 10, day: "2026-12-02"))
        do { try await r.finish(plan); XCTFail("faulted archive submitted") } catch {}
        XCTAssertEqual(r.writes, 0)
    }

    func testFreshStatusScopeCorrelationWindowAndKillSwitch() async throws {
        for kind in ["session", "epoch", "connection", "shrink", "outside", "reuse", "kill"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            let old = try r.status()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    switch kind {
                    case "session": return try r.status(scope: PageScope(device: "synthetic", session: 8, epoch: "keeper"))
                    case "epoch": return try r.status(scope: PageScope(device: "synthetic", session: 7, epoch: "different"))
                    case "connection": return try r.status(connection: UUID())
                    case "shrink": return try r.status(newest: 12)
                    case "outside": return try r.status(oldest: 12)
                    case "reuse": return old
                    default: try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch); return try r.status()
                    }
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
                XCTFail(kind)
            } catch {}
            XCTAssertEqual(r.writes, 0, kind)
        }
    }

    func testOnlyConsistentPrewriteGrowthPreservesTheQualifiedPermit() async throws {
        for change in ["growth", "oldest", "decrease", "free", "connection", "epoch"] {
            let r = try PhoneRig(newest: 46)
            let trial = try await r.plan()
            try await r.finish(trial)
            let oldest = trial.upTo + 1
            let plan = try requiredPlan(try await r.coordinator.planAfterSync(r.batch(oldest: oldest)))
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    switch change {
                    case "oldest": return try r.status(oldest: oldest + 1, newest: 47)
                    case "decrease": return try r.status(oldest: oldest, newest: 45)
                    case "free": return try r.status(oldest: oldest, newest: 47, freeDelta: 1)
                    case "connection": return try r.status(oldest: oldest, newest: 47, connection: UUID())
                    case "epoch": return try r.status(oldest: oldest, newest: 47,
                        scope: PageScope(device: r.scope.device, session: r.scope.session, epoch: "other"))
                    default: return try r.status(oldest: oldest, newest: 47)
                    }
                }, write: { _, _ in XCTFail("Changed status reached submission") },
                   observeBatch: { _ in throw StorageFreeingError.unexpectedBatch })
                XCTFail("Changed status was accepted")
            } catch let error as StorageFreeingError {
                XCTAssertEqual(error == .recordingGrew, change == "growth", change)
            }
            XCTAssertEqual(r.coordinator.automaticEnabled(for: r.scope), change == "growth", change)
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertEqual(r.writes, 1)
        }
    }

    func testTokenOneUseScopedRevokedAndExpired() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        var retained: AckBoundary.Token?
        try await r.coordinator.perform(plan, readStatus: { try r.status(oldest: r.writes == 0 ? 10 : 12) }, write: { token, status in
            retained = token
            try r.submit(token, status)
            XCTAssertThrowsError(try r.submit(token, status))
        }, observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertThrowsError(try r.submit(XCTUnwrap(retained), r.status()))
        for mode in ["expired", "wrong scope", "wrong connection", "revoked", "diagnostic"] {
            let grant = AckBoundary.Grant(connection: r.connection, expires: .now.advanced(by: .seconds(mode == "expired" ? -1 : 5)))
            let boundary = AckBoundary.evaluate(scope: r.scope, oldest: 10, newest: 11, checkpoint: nil, issueToken: true,
                                                grant: mode == "diagnostic" ? nil : grant) { _ in nil }
            let token = try XCTUnwrap(boundary.token)
            if mode == "revoked" { token.revoke() }
            let scope = mode == "wrong scope" ? try PageScope(device: "other", session: 7, epoch: "keeper") : r.scope
            XCTAssertThrowsError(try CommandPolicy.ack(token, scope: scope, connection: mode == "wrong connection" ? UUID() : r.connection,
                                                      index: 1) { _ in XCTFail(mode) })
        }
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
        r.backupAllowed = false
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        r.backupAllowed = true
        try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
    }

    func testFailedKillSwitchSaveRevokesOlderEnabledStateAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let r = try PhoneRig(directory: directory)
            try await r.finish(r.plan())
            XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
            let state = r.root.appending(path: "storage-freeing/state.json")
            let saved = directory.appending(path: "last-good-state")
            try FileManager.default.moveItem(at: state, to: saved)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            XCTAssertThrowsError(try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch))
            XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
            try FileManager.default.removeItem(at: state)
            try FileManager.default.moveItem(at: saved, to: state)
        }
        let reopened = try PhoneRig(directory: directory, load: true)
        XCTAssertFalse(reopened.coordinator.automaticEnabled(for: reopened.scope))
        XCTAssertFalse(reopened.coordinator.qualified(for: reopened.scope))
        XCTAssertThrowsError(try reopened.coordinator.setAutomatic(true, for: reopened.scope.device, epoch: reopened.scope.epoch))
    }

    func testPostWriteAnomaliesPersistEvidenceAndRequireNewTrial() async throws {
        for kind in ["redelivery", "missing", "free"] {
            let r = try PhoneRig()
            let plan = try await r.plan()
            do {
                try await r.coordinator.perform(plan, readStatus: {
                    if r.writes == 0 { return try r.status() }
                    if kind == "free" {
                        // Counter delta disagrees with the reported storage window.
                        return try r.status(oldest: 12, freeDelta: 1)
                    }
                    return try r.status(oldest: 12)
                }, write: { try r.submit($0, $1) }, observeBatch: { _ in
                    try r.batch(oldest: 12, pages: kind == "redelivery" ? [11, 12, 13] : [13])
                })
                XCTFail(kind)
            } catch {}
            XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
            XCTAssertFalse(r.notices.isEmpty)
            if r.coordinator.needsReconciliation {
                do { try await r.coordinator.reconcile(readStatus: { try r.status() }, observeBatch: { _ in try r.batch() }); XCTFail() }
                catch {}
            }
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertFalse(r.coordinator.qualified(for: r.scope))
            XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
            XCTAssertEqual(r.writes, 1)
            let evidence = try FileManager.default.contentsOfDirectory(atPath: r.root.appending(path: "storage-freeing").path)
            XCTAssertTrue(evidence.contains { UUID(uuidString: String($0.dropLast(5))) != nil })
        }
    }

    // Audit 62c73a2: after a normal session change, the oldest pages of the status window still
    // carry the earlier session. Each index is verified under its own session's ledger scope,
    // the token stays bound to the live status scope, and both sessions record the boundary.
    func testWindowSpanningSessionChangeQualifiesAndFreesBothSessions() async throws {
        let r = try PhoneRig(newest: 20, load: true)
        let earlier = try PageScope(device: r.scope.device, session: 6, epoch: r.scope.epoch)
        func scope(_ index: UInt32) -> PageScope { index <= 14 ? earlier : r.scope }
        for index in UInt32(10)...20 {
            try r.archive.capture(storageBuffer: synthetic(index, session: scope(index).session),
                                  scope: scope(index), index: index, day: "2026-12-02")
        }
        func window(oldest: UInt32) throws -> StorageFreeingBatch {
            var batch = StorageFreeingBatch(scope: r.scope, connection: r.connection)
            for index in oldest...20 { batch.receive(Wire.bytes(2, synthetic(index, session: scope(index).session))) }
            XCTAssertNil(batch.rejection)
            try batch.finish(r.status(oldest: oldest))
            return batch
        }
        assertNilValue(try await r.coordinator.planAfterSync(window(oldest: 10), supervisedTrial: true))
        r.elapsed = 86_400
        let plan = try requiredPlan(try await r.coordinator.planAfterSync(window(oldest: 10), supervisedTrial: true))
        XCTAssertEqual(plan.upTo, 18) // spans session 6 (10–14) and session 7 (15–18)
        var issued: AckBoundary.Token?
        try await r.coordinator.perform(plan, readStatus: { try r.status(oldest: r.writes == 0 ? 10 : 19) }, write: { token, status in
            issued = token
            try r.submit(token, status)
        }, observeBatch: { after in try r.batch(oldest: after.state.oldest) })
        XCTAssertEqual(issued?.scope, r.scope)
        XCTAssertEqual(r.writes, 1)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        let journal = try StorageFreeingJournalSnapshot(root: r.root)
        for index in UInt32(10)...20 {
            let entry = try XCTUnwrap(r.archive.committedEntry(scope: scope(index), index: index))
            XCTAssertEqual(journal.releasedFromPendant(entry), index <= 18, "\(index)")
        }
        // Redelivery below either session's confirmed boundary remains an anomaly.
        do { _ = try await r.coordinator.planAfterSync(window(oldest: 14)); XCTFail("Redelivery accepted") }
        catch StorageFreeingError.priorBoundary(let prior) { XCTAssertEqual(prior, 18) }
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertEqual(r.writes, 1)
    }

    func testWindowSessionsMustAdvanceWithIndexAndNeverExceedStatusSession() async throws {
        let r = try PhoneRig()
        var newer = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        newer.receive(Wire.bytes(2, synthetic(10, session: 8)))
        XCTAssertNotNil(newer.rejection)
        var reordered = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        for (index, session) in [(10, 6), (11, 7), (12, 6), (13, 7)] as [(UInt32, UInt32)] {
            reordered.receive(Wire.bytes(2, synthetic(index, session: session)))
        }
        XCTAssertNil(reordered.rejection)
        XCTAssertThrowsError(try reordered.finish(r.status())) {
            XCTAssertEqual($0 as? StorageFreeingError, .unexpectedBatch)
        }
        // An older-session page with no ledger row under its own session cannot qualify.
        var unarchived = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        unarchived.receive(Wire.bytes(2, synthetic(10, session: 6)))
        for index in UInt32(11)...13 { unarchived.receive(Wire.bytes(2, synthetic(index))) }
        try unarchived.finish(r.status())
        do { _ = try await r.coordinator.planAfterSync(unarchived, supervisedTrial: true); XCTFail("Unarchived page accepted") }
        catch StorageFreeingError.missingPage(let index) { XCTAssertEqual(index, 10) }
        XCTAssertEqual(r.writes, 0)
    }

    // Audit 62c73a2: offload must leave pages the Pendant still holds. Only a confirmed deletion
    // or the oldest index of the recorder's latest complete window releases a page.
    func testLatestCompleteWindowReleasesOnlyPagesBelowItsOldestIndex() async throws {
        let r = try PhoneRig(newest: 46)
        let other = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(5), scope: other, index: 5, day: "2026-12-02")
        func released(_ scope: PageScope, _ index: UInt32) throws -> Bool {
            try StorageFreeingJournalSnapshot(root: r.root).releasedFromPendant(XCTUnwrap(r.archive.committedEntry(scope: scope, index: index)))
        }
        XCTAssertFalse(try released(r.scope, 10))
        assertNilValue(try await r.coordinator.planAfterSync(r.batch()))
        for index in UInt32(10)...12 { XCTAssertFalse(try released(r.scope, index)) }
        // Another app freed 10 and 11. The next complete window starts at 12.
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        for index in UInt32(10)...13 { XCTAssertEqual(try released(r.scope, index), index < 12, "\(index)") }
        XCTAssertFalse(try released(other, 5)) // No window from that recorder yet.
        XCTAssertEqual(r.writes, 0)
    }

    // Audit 62c73a2: an unconfirmed outcome held iCloud offload forever. The next complete window
    // from the same recorder settles that hold. Freeing itself stays locked until a new trial.
    func testLaterCompleteWindowSettlesUnconfirmedOutcomeHoldButFreeingStaysLocked() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        do {
            try await r.coordinator.perform(plan, readStatus: {
                try r.writes == 0 ? r.status() : r.status(oldest: 12, freeDelta: 1)
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in try r.batch(oldest: 12) })
            XCTFail("Inconsistent counters were confirmed")
        } catch {}
        XCTAssertFalse(r.coordinator.needsReconciliation)
        var journal = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertFalse(try journal.permitsRemoval())
        XCTAssertNotNil(journal.holdNotice)
        // A complete window from a different recorder settles nothing.
        let other = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        var foreign = StorageFreeingBatch(scope: other, connection: r.connection)
        for index in UInt32(12)...13 { foreign.receive(Wire.bytes(2, synthetic(index))) }
        try foreign.finish(r.status(oldest: 12, scope: other))
        do { _ = try await r.coordinator.planAfterSync(foreign); XCTFail("Unarchived recorder accepted") } catch {}
        journal = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertFalse(try journal.permitsRemoval())
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        journal = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertTrue(try journal.permitsRemoval())
        XCTAssertNil(journal.holdNotice)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        XCTAssertEqual(r.writes, 1)
    }

    // Audit 62c73a2: Drive-only pages that can never enter this recorder's ACK no longer block
    // turning automatic freeing back on. A Drive-only page still in the window still does.
    func testReenablingAcceptsDriveOnlyPagesThatCannotEnterAnAck() async throws {
        let r = try PhoneRig()
        let other = try PageScope(device: "other", session: 3, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(1, session: 3), scope: other, index: 1, day: "2025-06-15")
        try r.archive.capture(storageBuffer: synthetic(5), scope: r.scope, index: 5, day: "2025-06-15")
        r.archive.setOffloadStore(PhoneDrive())
        try await r.finish(r.plan()) // confirms through 11; the latest complete window starts at 10
        let later = Date(timeIntervalSince1970: 1_900_000_000)
        func offload(_ scope: PageScope, _ index: UInt32) throws {
            let entry = try XCTUnwrap(r.archive.committedEntry(scope: scope, index: index))
            XCTAssertEqual(try r.archive.offload(entry, now: later) { true }, .offloaded)
        }
        try offload(other, 1)   // a second Pendant
        try offload(r.scope, 5) // freed by another app before the latest window
        try offload(r.scope, 11) // freed by Keeper
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        try offload(r.scope, 12)
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)) {
            XCTAssertEqual($0 as? ArchiveOffloadError, .phoneCopyRequired(12))
        }
        XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
        XCTAssertEqual(r.writes, 1)
    }

    // MARK: PR 9 review (4fdc377)

    /// A correlated OFF status payload for `observeSyncStatus`, on the rig's recorder.
    private func statusPayload(_ r: PhoneRig, oldest: UInt32, newest: UInt32, session: UInt32 = 7,
                               free: UInt64? = nil, total: UInt64 = 1_024) -> (Data, UInt32) {
        r.request += 1
        let used = UInt64(newest) + 1 >= UInt64(oldest) ? UInt64(newest) + 1 - UInt64(oldest) : 0
        let storage = Wire.integer(1, UInt64(oldest)) + Wire.integer(2, UInt64(newest)) + Wire.integer(3, UInt64(session))
            + Wire.integer(4, free ?? total - used) + Wire.integer(5, total)
        let reply = Wire.bytes(5, Wire.bytes(5, storage) + Wire.integer(6, 0)) + Wire.bytes(6, Wire.integer(1, UInt64(r.request)))
        return (reply, r.request)
    }

    private func released(_ r: PhoneRig, _ scope: PageScope, _ index: UInt32) throws -> Bool {
        try StorageFreeingJournalSnapshot(root: r.root).releasedFromPendant(XCTUnwrap(r.archive.committedEntry(scope: scope, index: index)))
    }

    /// Production maintenance's gate: released from the Pendant and no journal hold.
    private func maintenanceOffloads(_ r: PhoneRig, _ scope: PageScope, _ index: UInt32) throws -> Bool {
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: scope, index: index))
        let journal = try StorageFreeingJournalSnapshot(root: r.root)
        _ = try r.archive.offload(entry, now: Date(timeIntervalSince1970: 1_900_000_000)) {
            try journal.releasedFromPendant(entry) && journal.permitsRemoval()
        }
        return try r.archive.offloadedPage(entry) != nil
    }

    // Finding 1: a later session reusing low indices after an index reset must not inherit the
    // release boundary of an earlier session's complete window.
    func testLaterSessionAfterIndexResetDoesNotInheritReleaseBoundary() async throws {
        let r = try PhoneRig()
        r.archive.setOffloadStore(PhoneDrive())
        let earlier = try PageScope(device: r.scope.device, session: 6, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(5, session: 6), scope: earlier, index: 5, day: "2026-12-02")
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12))) // complete window 12–13, session 7
        // Session 8 restarts at index 1. Its sync is interrupted after page 1 was archived.
        let reset = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(1, session: 8), scope: reset, index: 1, day: "2026-12-02")
        XCTAssertFalse(try released(r, reset, 1))
        XCTAssertFalse(try maintenanceOffloads(r, reset, 1))
        // Pages of the window's own or an earlier session below its oldest index are still released.
        XCTAssertTrue(try released(r, r.scope, 10))
        XCTAssertTrue(try released(r, earlier, 5))
        XCTAssertTrue(try maintenanceOffloads(r, r.scope, 10))
        XCTAssertEqual(r.writes, 0)
    }

    // Finding 1: a correlated status below the recorded window (an index reset, even within the same
    // session) invalidates that window before any page of the new sync is archived.
    func testIndexRegressionInSyncStatusInvalidatesRecordedWindow() async throws {
        let r = try PhoneRig()
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        XCTAssertTrue(try released(r, r.scope, 10))
        let state = r.root.appending(path: "storage-freeing/state.json")
        let before = try Data(contentsOf: state)
        // A consistent later status changes nothing on disk.
        var (payload, id) = statusPayload(r, oldest: 12, newest: 20)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertEqual(try Data(contentsOf: state), before)
        // An uncorrelated reply is rejected.
        (payload, id) = statusPayload(r, oldest: 1, newest: 20)
        XCTAssertThrowsError(try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id + 1))
        XCTAssertTrue(try released(r, r.scope, 10))
        // Same session, indices restarted at 1.
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertFalse(try released(r, r.scope, 10))
        XCTAssertFalse(try released(r, r.scope, 11))
        // A later complete, verified window records a new boundary.
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        XCTAssertTrue(try released(r, r.scope, 10))
        XCTAssertEqual(r.writes, 0)
    }

    // Finding 2: after a confirmed deletion through 11, the Pendant delivers 10–13 again. The
    // redelivery locks freeing and also holds offload durably until a complete window shows 10–11 gone.
    func testRedeliveryAfterConfirmedBoundaryHoldsOffloadUntilPagesAreGone() async throws {
        let r = try PhoneRig()
        r.archive.setOffloadStore(PhoneDrive())
        try await r.finish(r.plan()) // confirms through 11
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 10)); XCTFail("Redelivery accepted") }
        catch StorageFreeingError.priorBoundary(let prior) { XCTAssertEqual(prior, 11) }
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        let journal = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertFalse(try journal.permitsRemoval())
        XCTAssertTrue(journal.holdNotice?.contains("10–11") == true, journal.holdNotice ?? "")
        XCTAssertFalse(try released(r, r.scope, 10))
        XCTAssertFalse(try maintenanceOffloads(r, r.scope, 10))
        // A complete, verified window without 10–11 clears it.
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        XCTAssertTrue(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        XCTAssertNil(try StorageFreeingJournalSnapshot(root: r.root).holdNotice)
        XCTAssertTrue(try maintenanceOffloads(r, r.scope, 10))
        XCTAssertEqual(r.writes, 1)
    }

    // Finding 2: an incomplete or rejected sync never reaches planning. Its starting status or a
    // delivered page at or below the confirmed boundary still holds offload; an empty Pendant clears it.
    func testStatusOrDeliveryBelowConfirmedBoundaryHoldsOffloadWithoutPlanning() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11
        var (payload, id) = statusPayload(r, oldest: 12, newest: 13)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertTrue(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        (payload, id) = statusPayload(r, oldest: 10, newest: 13)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        XCTAssertFalse(try released(r, r.scope, 10))
        // An empty Pendant with every slot free holds none of those pages.
        (payload, id) = statusPayload(r, oldest: 14, newest: 13)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertTrue(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        XCTAssertTrue(try released(r, r.scope, 10))
        // A rejected batch that still delivered page 11.
        var poisoned = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        poisoned.receive(Wire.bytes(2, synthetic(11)))
        poisoned.receive(Wire.bytes(2, synthetic(9, session: 8)))
        XCTAssertNotNil(poisoned.rejection)
        try r.coordinator.observeDeliveries(poisoned)
        let journal = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertFalse(try journal.permitsRemoval())
        XCTAssertTrue(journal.holdNotice?.contains("11–11") == true, journal.holdNotice ?? "")
        // Deliveries above the boundary hold nothing new.
        var clean = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        clean.receive(Wire.bytes(2, synthetic(12)))
        let state = try Data(contentsOf: r.root.appending(path: "storage-freeing/state.json"))
        try r.coordinator.observeDeliveries(clean)
        XCTAssertEqual(try Data(contentsOf: r.root.appending(path: "storage-freeing/state.json")), state)
        XCTAssertEqual(r.writes, 1)
    }

    // Finding 3: a batch that fails verification must not publish its window or settle holds.
    func testRejectedBatchPublishesNoWindowAndSettlesNoHold() async throws {
        let a = try PhoneRig()
        let p = try await a.plan()
        do {
            try await a.coordinator.perform(p, readStatus: {
                try a.writes == 0 ? a.status() : a.status(oldest: 12, freeDelta: 1)
            }, write: { try a.submit($0, $1) }, observeBatch: { _ in try a.batch(oldest: 12) })
            XCTFail("Inconsistent counters were confirmed")
        } catch {}
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: a.root).permitsRemoval())
        XCTAssertFalse(try released(a, a.scope, 10))
        // Equal count, but delivers 10 and omits 12 of the 12–13 window (default constructor).
        do { _ = try await a.coordinator.planAfterSync(a.batch(oldest: 12, pages: [10, 13])); XCTFail("Gapped batch accepted") }
        catch { XCTAssertEqual(error as? StorageFreeingError, .unexpectedBatch) }
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: a.root).permitsRemoval())
        XCTAssertFalse(try released(a, a.scope, 10))

        // Start and stop statuses match, but phone verification of page 12 fails.
        let q = try PhoneRig()
        let initial = try q.status(oldest: 12)
        var clean = StorageFreeingBatch(scope: q.scope, connection: q.connection, startingAt: initial.state)
        for index in UInt32(12)...13 { clean.receive(Wire.bytes(2, synthetic(index))) }
        try clean.finish(q.status(oldest: 12))
        q.decodeAllowed = false
        do { _ = try await q.coordinator.planAfterSync(clean); XCTFail("Undecodable page accepted") }
        catch { XCTAssertEqual(error as? StorageFreeingError, .unsafePage(12)) }
        XCTAssertFalse(try released(q, q.scope, 10))
        XCTAssertEqual(a.writes + q.writes, 1)
    }

    // Finding 4: a verified empty status from the same recorder settles an unconfirmed hold, but
    // records no window. An inconsistent or regressed empty status settles nothing.
    func testVerifiedEmptyStatusSettlesUnconfirmedHoldWithoutReleaseBoundary() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan() // complete window 10–13
        do {
            try await r.coordinator.perform(plan, readStatus: {
                try r.writes == 0 ? r.status() : r.status(oldest: 10)
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in try r.batch() })
            XCTFail("Unchanged storage was confirmed")
        } catch {}
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        // Not every slot free.
        var (payload, id) = statusPayload(r, oldest: 14, newest: 13, free: 1_000)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        // Another recorder's empty status.
        let other = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        (payload, id) = statusPayload(r, oldest: 14, newest: 13)
        try r.coordinator.observeSyncStatus(payload, scope: other, requestID: id)
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        // Regressed below the recorded window: anomalous, so it settles nothing.
        (payload, id) = statusPayload(r, oldest: 6, newest: 5)
        try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id)
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())

        let s = try PhoneRig()
        let sPlan = try await s.plan()
        do {
            try await s.coordinator.perform(sPlan, readStatus: {
                try s.writes == 0 ? s.status() : s.status(oldest: 10)
            }, write: { try s.submit($0, $1) }, observeBatch: { _ in try s.batch() })
        } catch {}
        XCTAssertFalse(try StorageFreeingJournalSnapshot(root: s.root).permitsRemoval())
        (payload, id) = statusPayload(s, oldest: 14, newest: 13)
        try s.coordinator.observeSyncStatus(payload, scope: s.scope, requestID: id)
        let journal = try StorageFreeingJournalSnapshot(root: s.root)
        XCTAssertTrue(try journal.permitsRemoval())
        XCTAssertNil(journal.holdNotice)
        // No boundary from the empty status: the earlier window's pages and any later session stay put.
        XCTAssertFalse(try released(s, s.scope, 12))
        let later = try PageScope(device: s.scope.device, session: 8, epoch: s.scope.epoch)
        try s.archive.capture(storageBuffer: synthetic(1, session: 8), scope: later, index: 1, day: "2026-12-02")
        XCTAssertFalse(try released(s, later, 1))
        XCTAssertFalse(s.coordinator.qualified(for: s.scope))
        XCTAssertEqual(r.writes + s.writes, 2)
    }

    // A sync the coordinator never saw (the iPhone was locked) cannot be trusted to agree with the
    // journal. Maintenance checks its window and keeps that recorder's pages if it contradicts one.
    func testUnobservedLatestWindowSuspendsContradictedReleases() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11; complete window from 10
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        var journal = try StorageFreeingJournalSnapshot(root: r.root)
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 10))
        journal.checkUnobservedWindow(device: r.scope.device, epoch: r.scope.epoch, oldest: 12, newest: 30, session: 7)
        XCTAssertTrue(journal.releasedFromPendant(entry))
        XCTAssertNil(journal.holdNotice)
        journal.checkUnobservedWindow(device: "other", epoch: r.scope.epoch, oldest: 1, newest: 30, session: 7)
        XCTAssertTrue(journal.releasedFromPendant(entry))
        // Reaches the confirmed boundary.
        journal.checkUnobservedWindow(device: r.scope.device, epoch: r.scope.epoch, oldest: 11, newest: 30, session: 7)
        XCTAssertFalse(journal.releasedFromPendant(entry))
        XCTAssertNotNil(journal.holdNotice)
        // A lower session than the recorded window.
        var older = try StorageFreeingJournalSnapshot(root: r.root)
        older.checkUnobservedWindow(device: r.scope.device, epoch: r.scope.epoch, oldest: 12, newest: 30, session: 6)
        XCTAssertFalse(older.releasedFromPendant(entry))
        XCTAssertEqual(r.writes, 1)
    }

    // PR 9 follow-up: the host may release a page of a recorder that no sync can reach again, without
    // a boundary. A contradicting unobserved window or a redelivery hold still keeps it.
    func testInactiveRecorderReleasesWithoutBoundaryButJournalHoldsStillApply() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11; complete window from 10
        var journal = try StorageFreeingJournalSnapshot(root: r.root)
        let entry = try XCTUnwrap(r.archive.committedEntry(scope: r.scope, index: 10))
        XCTAssertTrue(journal.releasedFromPendant(entry))
        XCTAssertTrue(journal.releasedFromPendant(scope: r.scope, index: 10))
        XCTAssertFalse(journal.releasedFromPendant(scope: r.scope, index: 12))
        XCTAssertTrue(journal.releasedFromPendant(scope: r.scope, index: 12, recorderInactive: true))
        let later = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        XCTAssertFalse(journal.releasedFromPendant(scope: later, index: 1))
        XCTAssertTrue(journal.releasedFromPendant(scope: later, index: 1, recorderInactive: true))
        journal.checkUnobservedWindow(device: r.scope.device, epoch: r.scope.epoch, oldest: 11, newest: 30, session: 7)
        XCTAssertFalse(journal.releasedFromPendant(scope: r.scope, index: 12, recorderInactive: true))
        XCTAssertFalse(journal.releasedFromPendant(scope: later, index: 1, recorderInactive: true))
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 10)); XCTFail("Redelivery accepted") }
        catch StorageFreeingError.priorBoundary(let prior) { XCTAssertEqual(prior, 11) }
        let held = try StorageFreeingJournalSnapshot(root: r.root)
        XCTAssertFalse(try held.permitsRemoval())
        XCTAssertFalse(held.releasedFromPendant(scope: r.scope, index: 10, recorderInactive: true))
        XCTAssertEqual(r.writes, 1)
    }

    #if os(Linux)
    func testSIGKILLBeforeWriteAfterWriteAndAfterConfirmation() async throws {
        for stage in ["before-write", "after-write", "during-observation", "after-confirm"] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["PendantCoreTests.PhoneStorageTests/testCrashProcess"]
            child.environment = ["PHONE_TEST_DIR": directory.path, "PHONE_TEST_STAGE": stage]
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let r = try PhoneRig(directory: directory, load: true)
            let floor: UInt32 = FileManager.default.fileExists(atPath: directory.appending(path: "flash-oldest-12").path) ? 12 : 10
            XCTAssertEqual(floor, stage == "before-write" ? 10 : 12)
            XCTAssertEqual(r.coordinator.needsReconciliation, stage != "after-confirm")
            var reads = 0
            do {
                try await r.coordinator.reconcile(readStatus: { reads += 1; return try r.status(oldest: floor) },
                    observeBatch: { _ in try r.batch(oldest: floor) })
                XCTAssertFalse(["before-write", "during-observation"].contains(stage))
            } catch { XCTAssertTrue(["before-write", "during-observation"].contains(stage)) }
            XCTAssertEqual(reads, stage == "after-confirm" ? 0 : 1)
            XCTAssertFalse(r.coordinator.needsReconciliation)
            XCTAssertEqual(r.coordinator.automaticEnabled(for: r.scope), ["after-write", "after-confirm"].contains(stage))
            XCTAssertEqual(r.writes, 0)
        }
    }

    func testCrashProcess() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PHONE_TEST_DIR"], let stage = env["PHONE_TEST_STAGE"] else {
            throw XCTSkip("Only the process-kill parent invokes the crash helper")
        }
        let r = try PhoneRig(directory: URL(fileURLWithPath: path))
        let plan = try await r.plan()
        try await r.coordinator.perform(plan, readStatus: { try r.status(oldest: r.writes == 0 ? 10 : 12) }, write: { token, status in
            if stage == "before-write" { _ = kill(getpid(), SIGKILL) }
            try r.submit(token, status)
            if stage == "after-write" { _ = kill(getpid(), SIGKILL) }
        }, observeBatch: { _ in
            if stage == "during-observation" { _ = kill(getpid(), SIGKILL) }
            return try r.batch(oldest: 12)
        })
        if stage == "after-confirm" { _ = kill(getpid(), SIGKILL) }
        XCTFail("Missed kill point")
    }
    #endif
}
