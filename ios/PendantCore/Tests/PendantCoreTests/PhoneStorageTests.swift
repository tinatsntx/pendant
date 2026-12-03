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
            XCTAssertEqual(journal.confirmedFreed(scope: scope(index), index: index), index <= 18, "\(index)")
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

    // Audit 62c73a2: Drive-only pages that can never enter this recorder's ACK do not block turning
    // automatic freeing back on: Keeper confirmed freeing them (one ACK frees the whole index prefix),
    // or they belong to another recorder. Any other Drive-only page of this recorder does.
    func testReenablingAcceptsDriveOnlyPagesThatCannotEnterAnAck() async throws {
        let r = try PhoneRig()
        let other = try PageScope(device: "other", session: 3, epoch: r.scope.epoch)
        try r.archive.capture(storageBuffer: synthetic(1, session: 3), scope: other, index: 1, day: "2025-06-15")
        try r.archive.capture(storageBuffer: synthetic(5), scope: r.scope, index: 5, day: "2025-06-15")
        r.archive.setOffloadStore(PhoneDrive())
        try await r.finish(r.plan()) // confirms through 11
        let later = Date(timeIntervalSince1970: 1_900_000_000)
        func offload(_ scope: PageScope, _ index: UInt32) throws {
            let entry = try XCTUnwrap(r.archive.committedEntry(scope: scope, index: index))
            XCTAssertEqual(try r.archive.offload(entry, now: later) { true }, .offloaded)
        }
        try offload(other, 1)    // a second Pendant
        try offload(r.scope, 5)  // below the confirmed ACK through 11
        try offload(r.scope, 11) // freed by Keeper
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertTrue(r.coordinator.automaticEnabled(for: r.scope))
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        try offload(r.scope, 12) // still on the Pendant as far as Keeper knows
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch)) {
            XCTAssertEqual($0 as? ArchiveOffloadError, .phoneCopyRequired(12))
        }
        XCTAssertFalse(r.coordinator.automaticEnabled(for: r.scope))
        XCTAssertEqual(r.writes, 1)
    }

    // MARK: Offload release (PR 9 redesign)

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

    @discardableResult
    private func observe(_ r: PhoneRig, oldest: UInt32, newest: UInt32, free: UInt64? = nil,
                         scope: PageScope? = nil) throws -> Data? {
        let (payload, id) = statusPayload(r, oldest: oldest, newest: newest, free: free)
        try r.coordinator.observeSyncStatus(payload, scope: scope ?? r.scope, requestID: id)
        return try? Data(contentsOf: r.root.appending(path: "storage-freeing/state.json"))
    }

    private func freed(_ r: PhoneRig, _ scope: PageScope, _ index: UInt32) throws -> Bool {
        try StorageFreeingJournalSnapshot(root: r.root).confirmedFreed(scope: scope, index: index)
    }

    private func hold(_ r: PhoneRig, device: String? = nil) throws -> String? {
        try StorageFreeingJournalSnapshot(root: r.root).holdReason(device: device ?? r.scope.device, epoch: r.scope.epoch)
    }

    // R1: only Keeper's own confirmed outcome frees a page for offload, for its exact scope. A complete
    // window says nothing about the pages below it, and nothing carries over to another session after
    // an index reset or to another recorder.
    func testOnlyAConfirmedKeeperDeletionReleasesAPage() async throws {
        let r = try PhoneRig()
        let reset = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        let other = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12))) // a complete window from 12
        for index in UInt32(10)...13 { XCTAssertFalse(try freed(r, r.scope, index), "\(index)") }
        try await r.finish(r.plan()) // confirms through 11
        for index in UInt32(10)...13 { XCTAssertEqual(try freed(r, r.scope, index), index <= 11, "\(index)") }
        XCTAssertFalse(try freed(r, reset, 1))
        XCTAssertFalse(try freed(r, other, 1))
        XCTAssertNil(try hold(r))
        XCTAssertTrue(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        XCTAssertEqual(r.writes, 1)
    }

    // A journal written by main 62c73a2 decodes. Fields an unmerged build of this PR wrote (a recorder's
    // "oldest page" floor) are ignored: such a floor never releases a page, e.g. one of a reset session.
    func testMainFormatJournalDecodesAndAnIntermediateFloorReleasesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope: [String: Any]
        do {
            let r = try PhoneRig(directory: directory)
            scope = ["device": r.scope.device, "session": r.scope.session, "epoch": r.scope.epoch]
            let recorder: [String: Any] = ["device": r.scope.device, "epoch": r.scope.epoch]
            let state: [String: Any] = ["ownerEnabled": true, "confirmedThrough": [scope, 11], "pendantOldest": [recorder, 90]]
            let bytes = try JSONSerialization.data(withJSONObject: state)
            let record = try JSONSerialization.data(withJSONObject: ["bytes": bytes.base64EncodedString(), "digest": SHA256.hex(bytes)])
            try record.write(to: r.root.appending(path: "storage-freeing/state.json"))
        }
        let r = try PhoneRig(directory: directory, load: true)
        let reset = try PageScope(device: r.scope.device, session: 8, epoch: r.scope.epoch)
        XCTAssertTrue(try freed(r, r.scope, 11))
        XCTAssertFalse(try freed(r, r.scope, 12))
        XCTAssertFalse(try freed(r, reset, 1))
        XCTAssertNil(try hold(r))
        XCTAssertTrue(r.coordinator.ownerWantsAutomatic)
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        // The decoded boundary still rejects redelivery.
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 10)); XCTFail("Redelivery accepted") }
        catch StorageFreeingError.priorBoundary(let prior) { XCTAssertEqual(prior, 11) }
        XCTAssertNotNil(try hold(r))
    }

    // An unconfirmed outcome holds only its own recorder's offload, not globally. Another recorder's
    // status and an empty status with slots in use settle nothing. The same recorder's next verified
    // status settles it. Freeing itself stays locked until a new trial.
    func testUnconfirmedOutcomeHoldsOnlyItsRecorderUntilItsNextVerifiedStatus() async throws {
        let r = try PhoneRig()
        let plan = try await r.plan()
        do {
            try await r.coordinator.perform(plan, readStatus: {
                try r.writes == 0 ? r.status() : r.status(oldest: 12, freeDelta: 1)
            }, write: { try r.submit($0, $1) }, observeBatch: { _ in try r.batch(oldest: 12) })
            XCTFail("Inconsistent counters were confirmed")
        } catch {}
        XCTAssertFalse(r.coordinator.needsReconciliation)
        XCTAssertTrue(try StorageFreeingJournalSnapshot(root: r.root).permitsRemoval())
        XCTAssertTrue(try hold(r)?.contains("not confirmed") == true)
        XCTAssertNil(try hold(r, device: "other"))
        XCTAssertFalse(try freed(r, r.scope, 10))
        let other = try PageScope(device: "other", session: 7, epoch: r.scope.epoch)
        try observe(r, oldest: 12, newest: 13, scope: other)
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 14, newest: 13, free: 1_000)
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 12, newest: 13)
        XCTAssertNil(try hold(r))
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertThrowsError(try r.coordinator.setAutomatic(true, for: r.scope.device, epoch: r.scope.epoch))
        XCTAssertEqual(r.writes, 1)
    }

    // A redelivery below a confirmed boundary holds that recorder durably. A complete, verified window
    // does not clear it. Only a later status past the held boundary, or a verified empty one, does.
    func testRedeliveryHoldClearsOnlyOnAStatusShowingThePagesGone() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 10)); XCTFail("Redelivery accepted") }
        catch StorageFreeingError.priorBoundary(let prior) { XCTAssertEqual(prior, 11) }
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        XCTAssertTrue(try hold(r)?.contains("10–11") == true)
        XCTAssertNil(try hold(r, device: "other"))
        assertNilValue(try await r.coordinator.planAfterSync(r.batch(oldest: 12)))
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 11, newest: 13)
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 12, newest: 13)
        XCTAssertNil(try hold(r))
        // A redelivery cleared by a verified empty status with every slot free.
        try observe(r, oldest: 10, newest: 13)
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 14, newest: 13, free: 1_000)
        XCTAssertNotNil(try hold(r))
        try observe(r, oldest: 14, newest: 13)
        XCTAssertNil(try hold(r))
        XCTAssertEqual(r.writes, 1)
    }

    // Every delivered page is checked before it is archived, even in a batch that is rejected or never
    // finishes. A page at or below any confirmed boundary of its recorder holds it, whatever session its
    // bytes carry. Pages above the boundary change nothing.
    func testDeliveredPageBelowAConfirmedBoundaryHoldsEvenInARejectedBatch() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11
        let before = try observe(r, oldest: 12, newest: 13)
        r.coordinator.observeDelivered(Wire.bytes(2, synthetic(12)) + Wire.bytes(2, synthetic(13)),
                                       device: r.scope.device, epoch: r.scope.epoch)
        XCTAssertEqual(try Data(contentsOf: r.root.appending(path: "storage-freeing/state.json")), before)
        r.coordinator.observeDelivered(Wire.bytes(2, synthetic(11)), device: "other", epoch: r.scope.epoch)
        XCTAssertNil(try hold(r))
        var poisoned = StorageFreeingBatch(scope: r.scope, connection: r.connection)
        for payload in [Wire.bytes(2, synthetic(9, session: 8)), Wire.bytes(2, synthetic(11))] {
            poisoned.receive(payload)
            r.coordinator.observeDelivered(payload, device: r.scope.device, epoch: r.scope.epoch)
        }
        XCTAssertNotNil(poisoned.rejection)
        XCTAssertTrue(try hold(r)?.contains("9–11") == true)
        try observe(r, oldest: 12, newest: 13)
        XCTAssertNil(try hold(r))
        XCTAssertEqual(r.writes, 1)
    }

    // A failed journal save never throws out of an observation, so it never stops a sync. The change
    // stays in memory and the recorder is reported as held. No ACK runs while the journal is behind.
    // The next save that succeeds writes what memory held and clears the fault. Freeing stays locked.
    func testJournalFaultHoldsTheRecorderInMemoryAndClearsOnTheNextSave() async throws {
        let r = try PhoneRig()
        try await r.finish(r.plan()) // confirms through 11
        let state = r.root.appending(path: "storage-freeing/state.json")
        let saved = try Data(contentsOf: state)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state.appending(path: "blocked"), withIntermediateDirectories: true)
        let (payload, id) = statusPayload(r, oldest: 10, newest: 13)
        XCTAssertNoThrow(try r.coordinator.observeSyncStatus(payload, scope: r.scope, requestID: id))
        r.coordinator.observeDelivered(Wire.bytes(2, synthetic(10)), device: r.scope.device, epoch: r.scope.epoch)
        XCTAssertEqual(r.coordinator.unsavedHoldDevices, [r.scope.device])
        XCTAssertTrue(r.notices.contains { $0.contains("could not be saved") }, "\(r.notices)")
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
        do { _ = try await r.coordinator.planAfterSync(r.batch(oldest: 12), supervisedTrial: true); XCTFail("Planned while faulted") }
        catch { XCTAssertEqual(error as? StorageFreeingError, .busy) }
        try FileManager.default.removeItem(at: state)
        try saved.write(to: state)
        XCTAssertNil(try hold(r)) // the file alone does not know yet
        try r.coordinator.setAutomatic(false, for: r.scope.device, epoch: r.scope.epoch)
        XCTAssertEqual(r.coordinator.unsavedHoldDevices, [])
        XCTAssertTrue(try hold(r)?.contains("10–11") == true)
        XCTAssertTrue(r.notices.last?.contains("saved again") == true, "\(r.notices)")
        try observe(r, oldest: 12, newest: 13)
        XCTAssertNil(try hold(r))
        XCTAssertFalse(r.coordinator.qualified(for: r.scope))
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
