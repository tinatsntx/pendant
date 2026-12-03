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

    // Audit 62c73a2: a Drive-only page with a valid receipt may stand in for the phone copy only when it
    // cannot enter an ACK on the recorder being enabled: Keeper confirmed freeing it, or it belongs to
    // another recorder (for example a Pendant the owner forgot).
    func testReenablingOmitsOnlyDriveOnlyPagesOffTheEnabledPendant() throws {
        let f = try Fixture(self)
        f.drive.uploaded = true
        XCTAssertEqual(try f.run(), .offloaded)
        let recorder = PendantRecorder(f.scope)
        XCTAssertThrowsError(try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [:], enabling: recorder)) {
            XCTAssertEqual($0 as? ArchiveOffloadError, .phoneCopyRequired(1))
        }
        try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [f.scope: 1], enabling: recorder)
        let other = PendantRecorder(device: "other", epoch: f.scope.epoch)
        try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [:], enabling: other)
        // An unreadable receipt cannot stand in for the phone copy.
        let receipt = f.root.appendingPathComponent("offload-index/" + f.entry.rawPath + ".json")
        try FileManager.default.removeItem(at: receipt)
        try Data("{}".utf8).write(to: receipt)
        XCTAssertThrowsError(try f.archive.verifyPhoneCopiesForEnabling(confirmedThrough: [:], enabling: other))
    }

    // Rule R2: "Forget this Pendant" is one marker per recorder in offload-index, which device backups
    // include. It is idempotent, survives reopening, and an interrupted write never takes effect.
    func testForgottenRecorderMarkersAreDurableIdempotentAndFailClosed() throws {
        var f = try Fixture(self)
        let folder = f.root.appendingPathComponent("offload-index/forgotten")
        XCTAssertFalse(try f.archive.isRecorderForgotten("synthetic"))
        XCTAssertEqual(try f.archive.forgottenRecorders(), [])
        try f.archive.forgetRecorder("synthetic")
        try f.archive.forgetRecorder("synthetic")
        XCTAssertTrue(try f.archive.isRecorderForgotten("synthetic"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("synthetic.json").path))
        XCTAssertThrowsError(try f.archive.forgetRecorder("../escape"))
        XCTAssertThrowsError(try f.archive.forgetRecorder(""))
        // A crash between writing and publishing a second marker leaves only its temporary file.
        let interrupted = folder.appendingPathComponent(".pending-" + UUID().uuidString)
        try Data("other".utf8).write(to: interrupted)
        XCTAssertEqual(try f.archive.forgottenRecorders(), ["synthetic"])
        try f.reopen()
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("recovery").path))
        XCTAssertEqual(try f.archive.forgottenRecorders(), ["synthetic"])
        try f.archive.rememberRecorder("synthetic")
        try f.archive.rememberRecorder("synthetic")
        XCTAssertFalse(try f.archive.isRecorderForgotten("synthetic"))
        XCTAssertEqual(try f.archive.forgottenRecorders(), [])
        // Anything but a regular marker fails closed.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("odd.json"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try f.archive.isRecorderForgotten("odd"))
        XCTAssertThrowsError(try f.archive.forgottenRecorders())
    }
}
