import Foundation
import XCTest
@testable import PendantCore

private final class FakeDrive: ArchiveCloudStore, @unchecked Sendable {
    var available = true
    var uploaded = false
    var downloaded = false
    var bytes: Data?
    var manifest: Data?
    var requested = false
    func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) {
        if self.bytes == nil { self.bytes = bytes }
        if self.manifest == nil { self.manifest = manifest }
    }
    func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
        try body(XCTUnwrap(bytes), XCTUnwrap(manifest), { self.uploaded })
    }
    func contentsOrRequestDownload(for entry: LedgerEntry) -> Data? { requested = true; return downloaded ? bytes : nil }
    func evictCachedPage(for entry: LedgerEntry) { downloaded = false }
}

final class ArchiveOffloadTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let backup: URL?
        let scope = try! PageScope(device: "test", session: 7, epoch: "test")
        let drive = FakeDrive()
        var archive: Archive
        let entry: LedgerEntry
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var raw: URL { root.appendingPathComponent(entry.rawPath) }
        init(_ test: XCTestCase, day: String = "2025-06-15", withBackup: Bool = false) throws {
            let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            test.addTeardownBlock { try FileManager.default.removeItem(at: sandbox) }
            root = sandbox.appendingPathComponent("primary")
            backup = withBackup ? sandbox.appendingPathComponent("backup") : nil
            if let backup { try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true) }
            archive = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
            try archive.capture(storageBuffer: synthetic(1), scope: scope, index: 1, day: day)
            entry = try XCTUnwrap(archive.committedEntry(scope: scope, index: 1))
            archive.setOffloadStore(drive)
        }
        func run(allowed: Bool = true) throws -> OffloadDisposition {
            try archive.offload(entry, now: now) { allowed }
        }
        mutating func reopen() throws {
            archive.close()
            archive = try Archive(root: root, backupRoot: backup, decodeVerified: { _, _ in true })
            archive.setOffloadStore(drive)
        }
    }

    func testRecordingTimeBoundariesAndNoOffloadAfterPhoneCatchesUp() throws {
        let received = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(RecordingTime.trusted(1_577_836_799_999, receivedAt: received))
        XCTAssertNotNil(RecordingTime.trusted(1_577_836_800_000, receivedAt: received))
        XCTAssertNotNil(RecordingTime.trusted(1_700_172_800_000, receivedAt: received))
        let cases: [UInt64?] = [1_000, nil, 1_700_172_800_001, .max]
        var f = try Fixture(self)
        for (offset, time) in cases.enumerated() {
            XCTAssertNil(RecordingTime.trusted(time, receivedAt: received))
            let index = UInt32(offset + 10)
            let bytes = synthetic(index, timestamp: time)
            let entry = try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: index,
                                                   day: "2023-11-14", receivedAt: received).entry
            try f.reopen()
            let replay = try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: index,
                                                   day: "2026-09-01", receivedAt: f.now).entry
            XCTAssertEqual(replay, entry)
            f.drive.uploaded = true
            XCTAssertEqual(try f.archive.offload(entry, now: f.now) { true }, .kept)
            XCTAssertNil(f.drive.bytes)
            XCTAssertEqual(try f.archive.verifiedPrimary(entry), bytes)
        }
    }

    func testRestoredLedgerTimesNeverGrantTrustToMissingOrHeldReceipts() throws {
        var f = try Fixture(self)
        let received = Date(timeIntervalSince1970: 1_700_000_000)
        for index: UInt32 in [11, 12] {
            let stamp: UInt64 = index == 11 ? 1_700_000_000_000 : 1_700_172_800_001
            let bytes = synthetic(index, timestamp: stamp)
            let entry = try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: index,
                                                   day: "2023-11-14", receivedAt: received).entry
            let pointer = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)/\(index).json")
            try FileManager.default.setAttributes([.modificationDate: f.now], ofItemAtPath: pointer.path)
            let date = Date(timeIntervalSince1970: Double(stamp) / 1000)
            XCTAssertEqual(RecordingTime.trusted(date, in: f.root, scope: f.scope, index: index), index == 11)
            try FileManager.default.removeItem(at: RecordingTime.hold(in: f.root, scope: f.scope, index: index))
            try f.reopen()
            _ = try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: index,
                                           day: "2026-09-01", receivedAt: f.now)
            XCTAssertNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: index))
            XCTAssertEqual(try f.archive.offload(entry, now: f.now) { true }, .kept)
        }
    }

    func testInterruptEveryStepAndReconcileAfterReopen() throws {
        for stop in OffloadStep.allCases {
            var f = try Fixture(self)
            f.drive.uploaded = true
            XCTAssertThrowsError(try f.archive.offload(f.entry, days: 30, now: f.now, journalAllowsRemoval: { true }) {
                if $0 == stop { throw CocoaError(.userCancelled) }
            })
            try f.reopen()
            XCTAssertEqual(f.archive.state, .ready)
            if !FileManager.default.fileExists(atPath: f.raw.path) {
                XCTAssertEqual(try f.archive.offloadedPage(f.entry)?.entry, f.entry)
                XCTAssertEqual(f.drive.bytes, synthetic(1))
                XCTAssertTrue(f.drive.uploaded)
            } else { XCTAssertEqual(try Data(contentsOf: f.raw), synthetic(1)) }
            _ = try f.run()
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.raw.path))
            XCTAssertEqual(try f.archive.offloadedPage(f.entry)?.entry, f.entry)
        }
    }

    func testHoldsAndUnavailableContainerRetainOriginal() throws {
        let f = try Fixture(self)
        XCTAssertEqual(try f.run(), .awaitingUpload)
        XCTAssertNil(try f.archive.offloadedPage(f.entry))
        f.drive.uploaded = true
        f.drive.available = false
        XCTAssertEqual(try f.run(), .kept)
        f.drive.available = true
        XCTAssertEqual(try f.run(allowed: false), .kept)
        let evidence = f.root.appendingPathComponent("conflicts/1-other.page")
        try FileManager.default.createDirectory(at: evidence.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: evidence)
        XCTAssertEqual(try f.run(), .kept)
        XCTAssertEqual(try Data(contentsOf: f.raw), synthetic(1))
        try FileManager.default.removeItem(at: evidence)
        let recovery = f.root.appendingPathComponent("recovery/pending")
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        try Data([2]).write(to: recovery.appendingPathComponent("unknown"))
        XCTAssertEqual(try f.run(), .kept)
    }

    func testAgeUsesRecordingDayWithClampedRetentionAndProtectsYesterday() throws {
        let calendar = Calendar.current
        let now = Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        for (age, days, keep) in [(0, 7, true), (1, 7, true), (7, 0, true), (8, 0, false),
                                  (30, 30, true), (31, 30, false), (366, 999, false)] {
            let day = fmt.string(from: try XCTUnwrap(calendar.date(byAdding: .day, value: -age, to: now)))
            let f = try Fixture(self, day: day)
            f.drive.uploaded = true
            XCTAssertEqual(try f.archive.offload(f.entry, olderThan: days, now: now) { true }, keep ? .kept : .offloaded)
        }
        let misfiled = try Fixture(self, day: "2020-01-01")
        misfiled.drive.uploaded = true
        let nextDay = Date(timeIntervalSince1970: 1_750_000_000 + 86_400)
        XCTAssertEqual(try misfiled.archive.offload(misfiled.entry, now: nextDay) { true }, .kept)
    }

    func testChangedContainerAndManifestCannotAuthorizeDeletion() throws {
        let f = try Fixture(self)
        _ = try f.run()
        f.drive.uploaded = true
        f.drive.manifest = Data()
        XCTAssertThrowsError(try f.run())
        f.drive.manifest = nil
        f.drive.bytes = Data([1])
        XCTAssertThrowsError(try f.run())
        XCTAssertEqual(try Data(contentsOf: f.raw), synthetic(1))
    }

    func testPendingJournalAndInterruptedIndexWrite() throws {
        var f = try Fixture(self)
        f.drive.uploaded = true
        let journal = f.root.appendingPathComponent("ledger/ack-trial.pending.json")
        try Data("{}".utf8).write(to: journal)
        XCTAssertEqual(try f.run(), .kept)
        try FileManager.default.removeItem(at: journal)
        let index = f.root.appendingPathComponent("offload-index/" + f.entry.rawPath + ".json")
        let parent = index.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: parent.appendingPathComponent(".pending-" + UUID().uuidString))
        try f.reopen()
        XCTAssertEqual(try Data(contentsOf: f.raw), synthetic(1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        XCTAssertEqual(try f.run(), .offloaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
    }

    func testDownloadRehashAndHistoricalCoverage() throws {
        var f = try Fixture(self, withBackup: true)
        f.drive.uploaded = true
        XCTAssertEqual(try f.run(), .offloaded)
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ledger/.raw-layout-v2"))
        try f.reopen()
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertEqual(f.archive.boundary(scope: f.scope, oldest: 1, newest: 1).verifiedThrough, 1)
        XCTAssertFalse(f.drive.requested)
        XCTAssertThrowsError(try f.archive.verifiedPrimary(f.entry)) { XCTAssertEqual($0 as? ArchiveOffloadError, .downloading) }
        XCTAssertTrue(f.drive.requested)
        f.drive.downloaded = true
        XCTAssertNil(f.archive.reverifyBoundary(scope: f.scope, oldest: 1, newest: 1).token)
        XCTAssertThrowsError(try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [:])) {
            XCTAssertEqual($0 as? ArchiveOffloadError, .phoneCopyRequired(1))
        }
        XCTAssertThrowsError(try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [f.scope: 0]))
        try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [f.scope: 1])
        XCTAssertNil(f.archive.reverifyBoundary(scope: f.scope, oldest: 1, newest: 1).token)
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertEqual(try f.archive.verifiedPrimary(f.entry), synthetic(1))
        f.drive.bytes = Data([9])
        XCTAssertThrowsError(try f.archive.verifiedPrimary(f.entry)) { XCTAssertEqual($0 as? ArchiveOffloadError, .changedCopy) }
        XCTAssertEqual(f.archive.state, .ready)
    }

    func testRecoveredFaultMarkersDoNotHoldOffloadAndMinimumRetentionOneDayWorks() throws {
        let calendar = Calendar.current
        let now = Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let twoDaysAgo = fmt.string(from: try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: now)))
        let f = try Fixture(self, day: twoDaysAgo)
        f.drive.uploaded = true
        // Historical recovered fault marker under recovery/faults/*.fault must NOT block cloud offload.
        let faultsDir = f.root.appendingPathComponent("recovery/faults")
        try FileManager.default.createDirectory(at: faultsDir, withIntermediateDirectories: true)
        try Data("io".utf8).write(to: faultsDir.appendingPathComponent(UUID().uuidString + ".fault"))
        // Default 7-day clamp still protects 2-day-old recordings.
        XCTAssertEqual(try f.archive.offload(f.entry, olderThan: 1, now: now) { true }, .kept)
        // Explicit minimumRetentionDays: 1 allows offloading 2-day-old recordings cleanly.
        XCTAssertEqual(try f.archive.offload(f.entry, olderThan: 1, minimumRetentionDays: 1, now: now) { true }, .offloaded)
    }

    func testFlashPageDiagnoseFailureReportsPrivacySafeStructuralReasons() throws {
        XCTAssertEqual(FlashPage.diagnoseFailure(storageBuffer: Data()), "emptyPayload")
        // Valid session (field 2 = 3) and index (field 5 = 10) with NO field 6 flash page bytes.
        let missingField6 = Data([0x10, 0x03, 0x28, 0x0a])
        let diagMissing = FlashPage.diagnoseFailure(storageBuffer: missingField6)
        XCTAssertTrue(diagMissing.hasPrefix("missingFlashPageField"), diagMissing)
        // Audio record with num_frames = 0 and no packet bytes (field 11 = 0 inside chunk.audio).
        let audioNoPkt = Data([0x58, 0x00])
        let chunk = Data([0x12, UInt8(audioNoPkt.count)]) + audioNoPkt
        let page = Data([0x08, 0x01, 0x1a, UInt8(chunk.count)]) + chunk
        let buf = Data([0x10, 0x03, 0x28, 0x0a, 0x32, UInt8(page.count)]) + page
        let diagEmpty = FlashPage.diagnoseFailure(storageBuffer: buf)
        XCTAssertTrue(diagEmpty.hasPrefix("emptyAudioRecordNoPacket"), diagEmpty)
    }

    func testFlashPageErasedHeaderRecognizesHeaderOnlyAndRejectsPayloads() throws {
        // Observed real Pendant erased-slot shapes: [1,2,3,4,5,7], [1,4,5,7], and [1,5,7] without field 6.
        let withSession = Data([0x08, 0x01, 0x10, 0x03, 0x18, 0x01, 0x20, 0x01, 0x28, 0x2a, 0x38, 0x01])
        let h1 = try XCTUnwrap(FlashPage.erasedHeader(storageBuffer: withSession))
        XCTAssertEqual(h1.index, 42)
        XCTAssertEqual(h1.session, 3)

        let omittedSession = Data([0x08, 0x01, 0x20, 0x01, 0x28, 0x2b, 0x38, 0x02])
        let h2 = try XCTUnwrap(FlashPage.erasedHeader(storageBuffer: omittedSession))
        XCTAssertEqual(h2.index, 43)
        XCTAssertNil(h2.session)

        let minimalHeader = Data([0x08, 0x01, 0x28, 0x2c, 0x38, 0x01])
        let h3 = try XCTUnwrap(FlashPage.erasedHeader(storageBuffer: minimalHeader))
        XCTAssertEqual(h3.index, 44)
        XCTAssertNil(h3.session)

        // Rejects empty data, truncated varints, envelopes carrying field 6 (even empty/corrupt), unknown fields, and missing index.
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data()))
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data([0x28, 0x80])))
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data([0x10, 0x03, 0x28, 0x2a, 0x32, 0x00])))
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data([0x10, 0x03, 0x28, 0x2a, 0x32, 0x02, 0x08, 0x01])))
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data([0x10, 0x03, 0x28, 0x2a, 0x48, 0x01]))) // field 9 unknown
        XCTAssertNil(FlashPage.erasedHeader(storageBuffer: Data([0x08, 0x01, 0x10, 0x03, 0x38, 0x01]))) // missing field 5
    }
}
