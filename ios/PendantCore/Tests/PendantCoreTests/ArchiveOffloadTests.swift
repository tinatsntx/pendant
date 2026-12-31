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

private extension Archive {
    func finishDates() throws {
        while !recordingTimeProgress.complete { try updateRecordingTimes() }
    }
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
            try archive.finishDates()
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

    func testLegacyClockBackfillUsesLookupTimeOnceAndPreservesArchiveBytes() throws {
        var f = try Fixture(self)
        let files = FileManager.default
        let received = Date(timeIntervalSince1970: 1_750_000_000)
        let stamps: [UInt64?] = [1_750_000_000_000, 1_750_172_800_000, 1_750_172_800_001, nil, 1_000]
        var entries = [f.entry]
        for index in 2...stamps.count {
            let bytes = synthetic(UInt32(index), timestamp: stamps[index - 1])
            let result = try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: UInt32(index),
                                                    day: "2025-06-15", receivedAt: f.now)
            entries.append(result.entry)
        }
        f.archive.close()
        let marker = RecordingTime.backfillMarker(in: f.root)
        try files.removeItem(at: marker)
        var originals: [URL: Data] = [:]
        for entry in entries {
            let receipt = try RecordingTime.hold(in: f.root, scope: f.scope, index: entry.index)
            try files.removeItem(at: receipt)
            let pointer = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)/\(entry.index).json")
            try files.setAttributes([.modificationDate: received], ofItemAtPath: pointer.path)
            originals[pointer] = try Data(contentsOf: pointer)
            let raw = f.root.appendingPathComponent(entry.rawPath)
            originals[raw] = try Data(contentsOf: raw)
        }
        let ledger = f.root.appendingPathComponent("ledger")
        for segment in try files.contentsOfDirectory(at: ledger, includingPropertiesForKeys: nil)
        where segment.pathExtension == "jsonl" {
            originals[segment] = try Data(contentsOf: segment)
        }
        XCTAssertFalse(try RecordingTime.backfillComplete(in: f.root))
        try f.reopen()
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
        for (url, bytes) in originals {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            if url.pathExtension == "json" {
                let attrs = try files.attributesOfItem(atPath: url.path)
                XCTAssertEqual(attrs[.modificationDate] as? Date, received)
                // Simulate restoring a backup with newer lookup times.
                try files.setAttributes([.modificationDate: f.now], ofItemAtPath: url.path)
            }
        }
        for _ in 0..<2 {
            for entry in entries {
                let stamp = stamps[Int(entry.index - 1)]
                let expected = RecordingTime.trusted(stamp, receivedAt: received)
                let file = try RecordingTime.hold(in: f.root, scope: f.scope, index: entry.index)
                XCTAssertEqual(try Data(contentsOf: file), RecordingTime.receipt(stamp, receivedAt: received))
                XCTAssertEqual(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: entry.index), expected)
            }
            try f.reopen()
        }
        f.drive.uploaded = true
        XCTAssertEqual(try f.archive.offload(entries[2], now: f.now) { true }, .kept)
        XCTAssertEqual(try f.run(), .offloaded)
    }

    func testInterruptedBackfillResumesWithoutReplacingDecisionsOrDownloadingOffloadedPages() throws {
        var f = try Fixture(self)
        f.drive.uploaded = true
        XCTAssertEqual(try f.run(), .offloaded)
        let received = Date(timeIntervalSince1970: 1_700_000_000)
        for index: UInt32 in [2, 3, 4] {
            _ = try f.archive.captureEntry(storageBuffer: synthetic(index), scope: f.scope, index: index,
                                           day: "2025-06-15", receivedAt: index == 2 ? received : f.now)
        }
        f.archive.close()
        let files = FileManager.default
        let marker = RecordingTime.backfillMarker(in: f.root)
        let decisions = try (1...4).map { try RecordingTime.hold(in: f.root, scope: f.scope, index: UInt32($0)) }
        // Pages 2 and 3 were published before interruption. Give their
        // lookups times that would produce the opposite answers on a retry.
        for index in [2, 3] {
            let path = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)/\(index).json")
            try files.setAttributes([.modificationDate: index == 2 ? f.now : received], ofItemAtPath: path.path)
        }
        for url in [marker, decisions[0], decisions[3]] { try files.removeItem(at: url) }
        let pending = decisions[3].deletingLastPathComponent().appendingPathComponent(".pending-\(UUID())")
        try Data("incomplete".utf8).write(to: pending)
        var published: [URL] = []
        let local = LocalFiles(beforePublish: { url in
            if url.path.contains("/clock-holds/") { published.append(url) }
        })
        f.archive = try Archive(root: f.root, backupRoot: nil, local: local)
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(published.isEmpty)
        try f.archive.finishDates()
        XCTAssertEqual(published.last, marker)
        XCTAssertEqual(Set(published.dropLast()), [decisions[0], decisions[3]])
        XCTAssertFalse(files.fileExists(atPath: pending.path))
        XCTAssertFalse(files.fileExists(atPath: f.root.appendingPathComponent("recovery/pending").path))
        XCTAssertFalse(f.drive.requested)
        XCTAssertFalse(files.fileExists(atPath: f.raw.path))
        XCTAssertEqual(try decisions.map { try Data(contentsOf: $0) }, [
            Data("trusted 1750000000000".utf8), Data([1]), Data("trusted 1750000000000".utf8), Data("trusted 1750000000000".utf8)
        ])
        f.archive.close()
        published.removeAll()
        f.archive = try Archive(root: f.root, backupRoot: nil, local: local)
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(published.isEmpty, "no clock writes on the second launch")
    }

    func testFailedBackfillMarkerRemovesOnlyItsOwnPendingFile() throws {
        var f = try Fixture(self)
        f.archive.close()
        let files = FileManager.default
        let marker = RecordingTime.backfillMarker(in: f.root)
        try files.removeItem(at: marker)
        var block = true
        let local = LocalFiles(beforePublish: { url in
            if url == marker && block { XCTAssertTrue(files.createFile(atPath: url.path, contents: Data([9]))) }
        })
        f.archive = try Archive(root: f.root, backupRoot: nil, local: local)
        defer { f.archive.close() }
        let directory = marker.deletingLastPathComponent()
        let other = directory.appending(path: ".pending-" + UUID().uuidString)
        try Data([7]).write(to: other)
        XCTAssertThrowsError(try f.archive.finishDates()) {
            XCTAssertEqual(($0 as NSError).code, CocoaError.fileWriteFileExists.rawValue)
        }
        XCTAssertFalse(f.archive.recordingTimeProgress.complete)
        XCTAssertEqual(try Data(contentsOf: marker), Data([9]))
        XCTAssertEqual(try Data(contentsOf: other), Data([7]))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".pending-") },
                       [other.lastPathComponent])
        block = false
        try files.removeItem(at: marker)
        try f.archive.finishDates()
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
    }

    func testFailedBackfillPublicationRemovesOnlyItsOwnPendingFile() throws {
        let f = try Fixture(self)
        defer { f.archive.close() }
        let receipt = try RecordingTime.hold(in: f.root, scope: f.scope, index: 1)
        let directory = receipt.deletingLastPathComponent()
        let other = directory.appending(path: ".pending-" + UUID().uuidString)
        try Data([7]).write(to: other)
        let original = try Data(contentsOf: receipt)
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertThrowsError(try LocalFiles().publishBackfill(Data([1]), to: receipt, replacingTorn: false)) {
            XCTAssertEqual(($0 as NSError).code, CocoaError.fileWriteFileExists.rawValue)
        }
        XCTAssertEqual(try Data(contentsOf: receipt), original)
        XCTAssertEqual(try Data(contentsOf: other), Data([7]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), before.sorted())
    }

    func testDateSlicesYieldAndResumeWithoutReadingFinishedPagesOrReplacingLiveDecisions() throws {
        final class Reads: DurableFiles {
            let base = LocalFiles()
            var pages: [String] = []
            func read(_ url: URL) throws -> Data {
                if url.pathExtension == "page" { pages.append(url.lastPathComponent) }
                return try base.read(url)
            }
            func writeOnce(_ bytes: Data, to url: URL) throws { try base.writeOnce(bytes, to: url) }
            func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
                try base.append(bytes, through: handle, at: url)
            }
        }
        var f = try Fixture(self)
        for i: UInt32 in 2...70 {
            try f.archive.capture(storageBuffer: synthetic(i), scope: f.scope, index: i, day: "2025-06-15")
        }
        f.archive.close()
        let receipt = { [root = f.root, scope = f.scope] (i: UInt32) in
            try RecordingTime.hold(in: root, scope: scope, index: i)
        }
        // Build 369 stopped halfway through publication, before its directory barriers.
        try FileManager.default.removeItem(at: RecordingTime.backfillMarker(in: f.root))
        for i: UInt32 in 36...70 { try FileManager.default.removeItem(at: receipt(i)) }
        let reads = Reads()
        f.archive = try Archive(root: f.root, backupRoot: nil, files: reads)
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(reads.pages.isEmpty)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: f.root))
        XCTAssertFalse(f.archive.recordingTimeProgress.complete)
        f.archive.setOffloadStore(f.drive)
        f.drive.uploaded = true
        XCTAssertEqual(try f.run(), .kept)
        XCTAssertNil(f.drive.bytes)
        try f.archive.updateRecordingTimes()
        XCTAssertTrue((1...32).contains(f.archive.recordingTimeProgress.done))
        while reads.pages.count < 3 {
            try f.archive.updateRecordingTimes { reads.pages.count == 3 }
        }
        XCTAssertEqual(reads.pages.count, 3)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: f.root))
        // A new page would look trustworthy at lookup time, but arrived with a fast clock.
        _ = try f.archive.captureEntry(storageBuffer: synthetic(71), scope: f.scope, index: 71,
                                       day: "2023-11-14", receivedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(f.archive.recordingTimeProgress.total, 71)
        XCTAssertEqual(try Data(contentsOf: receipt(71)), Data([1]))
        f.archive.close()
        f.archive = try Archive(root: f.root, backupRoot: nil, files: reads)
        try f.archive.finishDates()
        XCTAssertEqual(reads.pages.count, 35)
        XCTAssertEqual(Set(reads.pages).count, 35)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
        for i: UInt32 in 1...70 {
            XCTAssertEqual(try Data(contentsOf: receipt(i)), Data("trusted 1750000000000".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: receipt(71)), Data([1]))
    }

    func testLockDuringBackfillPausesWithoutVetoingUnreadPagesAndResumesOnUnlock() throws {
        final class ProtectedFiles: DurableFiles {
            let base = LocalFiles(protection: .completeUnlessOpen)
            var denied: Error?
            func read(_ url: URL) throws -> Data {
                if url.pathExtension == "page", let denied { throw denied }
                return try base.read(url)
            }
            func writeOnce(_ bytes: Data, to url: URL) throws { try base.writeOnce(bytes, to: url) }
            func append(_ bytes: Data, through handle: FileHandle, at url: URL) throws {
                try base.append(bytes, through: handle, at: url)
            }
        }

        // The kernel can deny a read before the lock notification reaches Keeper.
        for denial: Error? in [POSIXError(.EPERM), CocoaError(.fileReadNoPermission), nil] {
            let f = try Fixture(self)
            for index: UInt32 in 2...9 {
                try f.archive.capture(storageBuffer: synthetic(index), scope: f.scope, index: index, day: "2025-06-15")
            }
            let damaged = try XCTUnwrap(f.archive.committedEntry(scope: f.scope, index: 9))
            f.archive.close()
            try Data([0]).write(to: f.root.appendingPathComponent(damaged.rawPath))
            try FileManager.default.removeItem(at: f.root.appendingPathComponent("clock-holds"))
            let receipts = try (1...9).map { try RecordingTime.hold(in: f.root, scope: f.scope, index: UInt32($0)) }
            let files = ProtectedFiles()
            weak var opening: Archive?
            let local = LocalFiles(protection: .completeUnlessOpen, beforePublish: { url in
                guard url == receipts[2] else { return }
                if let denial { files.denied = denial }
                else { opening?.markProtectedDataUnavailable() }
            })
            let archive = try Archive(root: f.root, backupRoot: nil, local: local, files: files,
                                      protectedDataAvailable: false)
            defer { archive.close() }
            opening = archive
            try archive.setProtectedDataAvailable(true)
            XCTAssertEqual(archive.state, .ready)
            XCTAssertThrowsError(try archive.finishDates())
            XCTAssertEqual(archive.state, .ready)
            XCTAssertEqual(archive.recordingTimeProgress.done, 3)
            XCTAssertFalse(try RecordingTime.backfillComplete(in: f.root))
            for url in receipts.prefix(3) { XCTAssertTrue(try LocalFiles.exists(url)) }
            for url in receipts.dropFirst(3) { XCTAssertFalse(try LocalFiles.exists(url)) }

            files.denied = nil
            try archive.setProtectedDataAvailable(true)
            try archive.finishDates()
            XCTAssertEqual(archive.state, .ready)
            XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
            for index: UInt32 in 1...8 {
                XCTAssertEqual(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: index),
                               Date(timeIntervalSince1970: 1_750_000_000))
            }
            XCTAssertEqual(try Data(contentsOf: receipts[8]), Data([1]))
        }
    }

    func testDamagedLegacyPagesCannotBlockHealthyDatesOrTranscriptReadiness() throws {
        var f = try Fixture(self)
        let files = FileManager.default
        var entries = [f.entry]
        for index: UInt32 in 2...6 {
            // The hash of page 3 is correct, but a truncated field follows its plausible timestamp.
            let broken = Wire.integer(2, 7) + Wire.integer(5, 3) +
                Wire.bytes(6, Wire.integer(1, 1_750_000_000_000) + Data([0x1a, 0x08]))
            let bytes = index == 3 ? broken : synthetic(index)
            entries.append(try f.archive.captureEntry(storageBuffer: bytes, scope: f.scope, index: index,
                                                      day: "2025-06-15", receivedAt: f.now).entry)
        }
        f.archive.close()
        let raw = entries.map { f.root.appendingPathComponent($0.rawPath) }
        try files.removeItem(at: f.root.appendingPathComponent("clock-holds"))
        try files.removeItem(at: raw[0])
        try synthetic(2, timestamp: 1_750_000_000_001).write(to: raw[1])
        try files.removeItem(at: raw[3])
        let manifest = f.root.appendingPathComponent("offload-index/" + entries[3].rawPath + ".json")
        try files.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("incomplete".utf8).write(to: manifest)
        try files.removeItem(at: raw[4])
        try files.createDirectory(at: raw[4], withIntermediateDirectories: false)
        let segments = try files.contentsOfDirectory(at: f.root.appendingPathComponent("ledger"),
                                                     includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
        let originals = try (segments + [raw[1], raw[2], raw[5], manifest]).map { ($0, try Data(contentsOf: $0)) }
        for _ in 0..<2 {
            try f.reopen()
            XCTAssertEqual(f.archive.state, .ready)
            XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root), "the transcript store can open")
            for index: UInt32 in 1...5 {
                let hold = try RecordingTime.hold(in: f.root, scope: f.scope, index: index)
                XCTAssertEqual(try Data(contentsOf: hold), Data([1]))
                XCTAssertNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: index))
            }
            XCTAssertEqual(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: 6),
                           Date(timeIntervalSince1970: 1_750_000_000))
            for (url, bytes) in originals { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            XCTAssertFalse(files.fileExists(atPath: raw[0].path))
            XCTAssertFalse(files.fileExists(atPath: raw[3].path))
        }
    }

    func testRebuiltAndNonFileLookupsCannotSupplyLegacyReceiptTimes() throws {
        var f = try Fixture(self)
        for index: UInt32 in 2...3 {
            try f.archive.capture(storageBuffer: synthetic(index), scope: f.scope, index: index, day: "2025-06-15")
        }
        f.archive.close()
        let files = FileManager.default
        try files.removeItem(at: f.root.appendingPathComponent("clock-holds"))
        let folder = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)")
        try files.removeItem(at: folder.appendingPathComponent("1.json"))
        let odd = folder.appendingPathComponent("2.json")
        try files.removeItem(at: odd)
        try files.createDirectory(at: odd, withIntermediateDirectories: false)
        try f.reopen()
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
        for index: UInt32 in 1...2 {
            let hold = try RecordingTime.hold(in: f.root, scope: f.scope, index: index)
            XCTAssertEqual(try Data(contentsOf: hold), Data([1]))
        }
        XCTAssertNotNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: 3))
    }

    func testClockAndLookupPathsRejectDecodedTraversalAndSymlinks() throws {
        let f = try Fixture(self)
        for name in ["", ".", "..", "1/2", "../1", "1/../2", "/1", "1\u{0}"] {
            XCTAssertThrowsError(try PageScope.checkedFile(in: f.root, scopeDirectory: f.scope.directoryName, name: name))
        }
        let crafted = Data(#"{"device":"test","session":7,"epoch":"../outside"}"#.utf8)
        let invalid = try JSONDecoder().decode(PageScope.self, from: crafted)
        XCTAssertThrowsError(try RecordingTime.hold(in: f.root, scope: invalid, index: 1))
        XCTAssertThrowsError(try f.archive.committedEntry(scope: invalid, index: 1))
        XCTAssertNil(RecordingTime.trustedDate(in: f.root, scope: invalid, index: 1))
        f.archive.close()
        let files = FileManager.default
        let hold = try RecordingTime.hold(in: f.root, scope: f.scope, index: 1)
        let target = f.root.appendingPathComponent("other")
        try files.moveItem(at: hold, to: target)
        try files.createSymbolicLink(at: hold, withDestinationURL: target)
        try files.removeItem(at: RecordingTime.backfillMarker(in: f.root))
        let reopened = try Archive(root: f.root, backupRoot: nil)
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertThrowsError(try reopened.updateRecordingTimes())
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertFalse(try RecordingTime.backfillComplete(in: f.root))
        XCTAssertEqual(try Data(contentsOf: target), Data("trusted 1750000000000".utf8))
    }

    func testColdTranscriptReaderChecksEveryPageAcrossASavedClip() throws {
        let f = try Fixture(self)
        let requested = ProcessInfo.processInfo.environment["PENDANT_PREVIEW_PAGES"]
        let count = min(4096, max(3, UInt32(requested ?? "") ?? 3))
        for index in 2...count {
            try f.archive.capture(storageBuffer: synthetic(index), scope: f.scope, index: index, day: "2025-06-15")
        }
        try f.archive.finishDates()
        f.archive.close()
        let root = f.root.resolvingSymlinksInPath()
        let start = ContinuousClock.now
        let reader = try Archive.TranscriptPageReader(in: root)
        for index in 1...count {
            let result = try reader.audio(scope: f.scope, index: index)
            XCTAssertEqual(result.entry.index, index)
            XCTAssertGreaterThan(result.packets, 0)
        }
        try reader.checkMarkers()
        if requested != nil { print("Synthetic cold preview pages=\(count) time=\(start.duration(to: .now))") }
        XCTAssertFalse(f.drive.requested)
    }

    func testColdTranscriptReaderRequiresAllPublishedEvidenceWithoutOpeningAWriter() throws {
        let f = try Fixture(self)
        try f.archive.finishDates()
        f.archive.close()
        let root = f.root.resolvingSymlinksInPath()
        let fm = FileManager.default
        let ledger = root.appending(path: "ledger")
        let initial = try fm.contentsOfDirectory(atPath: ledger.path).sorted()
        let pages = try Archive.TranscriptPageReader(in: root)
        let page = try pages.audio(scope: f.scope, index: 1)
        XCTAssertEqual(page.entry, f.entry)
        XCTAssertEqual(page.packets, FlashPage(storageBuffer: synthetic(1)).frames.count)
        XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 2))
        let route = ledger.appending(path: "locations/\(f.scope.directoryName)/1.path")
        let lookup = ledger.appending(path: "index/\(f.scope.directoryName)/1.json")
        let hold = try RecordingTime.hold(in: root, scope: f.scope, index: 1)
        let raw = root.appending(path: f.entry.rawPath)
        let location = try JSONDecoder().decode(Ledger.Location.self, from: Data(contentsOf: lookup))
        let segment = ledger.appending(path: location.segment)
        for url in [route, lookup, hold, raw, segment] {
            let original = try Data(contentsOf: url)
            try Data([0]).write(to: url)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
            try fm.removeItem(at: url)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
            let copy = root.appending(path: "substitute")
            try original.write(to: copy)
            try fm.createSymbolicLink(at: url, withDestinationURL: copy)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
            try fm.removeItem(at: url)
            try fm.linkItem(at: copy, to: url)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
            try fm.removeItem(at: url)
            try fm.removeItem(at: copy)
            try original.write(to: url)
            XCTAssertEqual(try pages.audio(scope: f.scope, index: 1).entry, f.entry)
        }
        // Copies have identical names and bytes but no longer designate
        // the folders the worker started with. A new reader can recheck.
        for directory in [raw.deletingLastPathComponent(), root.appending(path: "raw"),
                          route.deletingLastPathComponent(), lookup.deletingLastPathComponent(), ledger] {
            let original = root.appending(path: "original")
            try fm.moveItem(at: directory, to: original)
            try fm.copyItem(at: original, to: directory)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
            let fresh = try Archive.TranscriptPageReader(in: root)
            XCTAssertEqual(try fresh.audio(scope: f.scope, index: 1).entry, f.entry)
            try fm.removeItem(at: directory)
            try fm.moveItem(at: original, to: directory)
            XCTAssertEqual(try pages.audio(scope: f.scope, index: 1).entry, f.entry)
        }
        let invalid = try JSONDecoder().decode(PageScope.self, from: Data(#"{"device":"test","session":7,"epoch":"../outside"}"#.utf8))
        XCTAssertThrowsError(try pages.audio(scope: invalid, index: 1))
        let bytes = try Data(contentsOf: lookup)
        for offset: UInt64 in [.max, UInt64(Int64.max) - UInt64(Ledger.maximumRecordSize), 1] {
            let misplaced = Ledger.Location(segment: location.segment, offset: offset, length: location.length,
                                            digest: location.digest)
            try JSONEncoder().encode(misplaced).write(to: lookup)
            XCTAssertThrowsError(try pages.audio(scope: f.scope, index: 1))
        }
        try bytes.write(to: lookup)
        XCTAssertEqual(try pages.audio(scope: f.scope, index: 1).entry, f.entry)
        for name in [".fault", ".writer-lock", "quarantine/unresolved"] {
            let file = root.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
            XCTAssertThrowsError(try pages.checkMarkers())
            XCTAssertThrowsError(try Archive.TranscriptPageReader(in: root))
            try fm.removeItem(at: file)
        }
        try pages.checkMarkers()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: ledger.path).sorted(), initial)
        try fm.removeItem(at: RecordingTime.backfillMarker(in: root))
        XCTAssertThrowsError(try pages.checkMarkers())
        XCTAssertThrowsError(try Archive.TranscriptPageReader(in: root))
    }

    func testReceiptReaderNeverReusesADateOrFollowsAReplacedFileOrDirectory() throws {
        let f = try Fixture(self)
        f.archive.close()
        let reader = try XCTUnwrap(RecordingTime.ReceiptReader(in: f.root))
        let expected = Date(timeIntervalSince1970: 1_750_000_000)
        func current() -> Date? { reader.trustedDate(scope: f.scope, index: 1) }
        let bytes = Data("trusted 1750000000000".utf8)
        XCTAssertEqual(current(), expected)
        XCTAssertNil(reader.trustedDate(scope: f.scope, index: 2))
        let crafted = Data(#"{"device":"test","session":7,"epoch":"../outside"}"#.utf8)
        let invalid = try JSONDecoder().decode(PageScope.self, from: crafted)
        XCTAssertNil(reader.trustedDate(scope: invalid, index: 1))
        XCTAssertEqual(current(), expected)
        let files = FileManager.default
        let hold = try RecordingTime.hold(in: f.root, scope: f.scope, index: 1)
        let pointer = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)/1.json")
        let other = f.root.appendingPathComponent("other-file")
        for bad in [Data([1]), Data("trusted 1750".utf8), Data("trusted 1750000000000 ".utf8), Data(count: 1024)] {
            try bad.write(to: hold, options: .atomic)
            XCTAssertNil(current())
        }
        try bytes.write(to: hold, options: .atomic)
        XCTAssertEqual(current(), expected)
        for url in [hold, pointer] {
            try files.moveItem(at: url, to: other)
            XCTAssertNil(current())
            try files.createSymbolicLink(at: url, withDestinationURL: other)
            XCTAssertNil(current())
            try files.removeItem(at: url)
            try files.linkItem(at: other, to: url)
            XCTAssertNil(current())
            try files.removeItem(at: url)
            try files.moveItem(at: other, to: url)
            XCTAssertEqual(current(), expected)
        }
        let folder = hold.deletingLastPathComponent()
        try files.moveItem(at: folder, to: other)
        try files.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertNil(current(), "The old descriptor must not vouch for a directory moved out of scope")
        XCTAssertNil(RecordingTime.ReceiptReader(in: f.root)?.trustedDate(scope: f.scope, index: 1))
    }

    func testReceiptReaderMatchesColdPathAcrossSyntheticPages() throws {
        let f = try Fixture(self)
        f.archive.close()
        let files = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let count = min(100_000, max(64, Int(env["PENDANT_RECEIPT_READS"] ?? "") ?? 64))
        let folder = f.root.appendingPathComponent("clock-holds/\(f.scope.directoryName)")
        let index = f.root.appendingPathComponent("ledger/index/\(f.scope.directoryName)")
        for i in 2...count {
            if i % 29 != 0 {
                let bytes = i % 7 == 0 ? Data([1]) : Data("trusted \(1_750_000_000_000 + i)".utf8)
                try bytes.write(to: folder.appendingPathComponent(String(i)))
            }
            if i % 17 != 0 { try Data("{}".utf8).write(to: index.appendingPathComponent("\(i).json")) }
        }
        let start = ContinuousClock.now
        let expected = (1...count).map { RecordingTime.trustedDate(in: f.root, scope: f.scope, index: UInt32($0)) }
        let before = ContinuousClock.now
        let reader = try XCTUnwrap(RecordingTime.ReceiptReader(in: f.root))
        let actual = (1...count).map { reader.trustedDate(scope: f.scope, index: UInt32($0)) }
        let end = ContinuousClock.now
        XCTAssertEqual(expected, actual)
        XCTAssertNotNil(actual[0])
        XCTAssertNil(actual[16])
        XCTAssertTrue(files.fileExists(atPath: folder.path))
        if env["PENDANT_RECEIPT_READS"] != nil {
            print("Synthetic receipt reads=\(count) baseline=\(before - start) scoped=\(end - before) dated=\(actual.compactMap { $0 }.count)")
        }
    }

    func testTornBackfillDecisionBecomesVetoBeforeCompletion() throws {
        var f = try Fixture(self)
        f.archive.close()
        let receipt = try RecordingTime.hold(in: f.root, scope: f.scope, index: 1)
        try FileManager.default.removeItem(at: RecordingTime.backfillMarker(in: f.root))
        try Data("trusted 17500".utf8).write(to: receipt)
        XCTAssertNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: 1))
        try f.reopen()
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
        XCTAssertEqual(try Data(contentsOf: receipt), Data([1]))
        XCTAssertNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: 1))
    }

    /// Set PENDANT_CLOCK_TIMING=1 to measure a large first open on the test volume.
    /// Seed a sealed segment directly so the timer excludes live capture barriers.
    func testBackfillAcrossScopesAndTimeFirstOpen() throws {
        var f = try Fixture(self)
        f.archive.close()
        let large = ProcessInfo.processInfo.environment["PENDANT_CLOCK_TIMING"] == "1"
        let count: UInt32 = large ? 20_000 : 10
        let files = FileManager.default
        try files.removeItem(at: f.root.appendingPathComponent("clock-holds"))
        let segment = f.root.appendingPathComponent("ledger/\(UUID()).jsonl")
        let encoder = JSONEncoder()
        var log = Data()
        let scope = try PageScope(device: "second", session: 7, epoch: "test")
        let folder = "raw/2025-06-15/\(scope.directoryName)"
        let pointers = f.root.appendingPathComponent("ledger/index/\(scope.directoryName)")
        for url in [pointers, f.root.appendingPathComponent(folder)] {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for index in 2...count {
            let page = synthetic(index)
            let path = "\(folder)/\(index).page"
            try page.write(to: f.root.appendingPathComponent(path))
            let entry = LedgerEntry(scope: scope, index: index, rawPath: path, sha256: SHA256.hex(page),
                                    classification: .audio, verified: true, backupVerified: false, ackable: false)
            let line = try encoder.encode(entry) + Data([10])
            let location = Ledger.Location(segment: segment.lastPathComponent, offset: UInt64(log.count),
                                           length: line.count, digest: SHA256.hex(line))
            try encoder.encode(location).write(to: pointers.appendingPathComponent("\(index).json"))
            log.append(line)
        }
        try log.write(to: segment)
        try Data(String(log.count).utf8).write(to: segment.appendingPathExtension("sealed"))
        let start = ContinuousClock.now
        try f.reopen()
        let elapsed = start.duration(to: .now)
        XCTAssertEqual(f.archive.state, .ready)
        XCTAssertTrue(try RecordingTime.backfillComplete(in: f.root))
        XCTAssertNotNil(RecordingTime.trustedDate(in: f.root, scope: f.scope, index: 1))
        XCTAssertNotNil(RecordingTime.trustedDate(in: f.root, scope: scope, index: count))
        let directory = try RecordingTime.hold(in: f.root, scope: scope, index: count).deletingLastPathComponent()
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path).count, Int(count) - 1)
        if large { print("Archive open plus slices including \(count) clock decisions took \(elapsed)") }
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
