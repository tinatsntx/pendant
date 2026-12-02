import Foundation
import XCTest
import PendantCore
@testable import PendantKeeper

final class StorageOffloadTests: XCTestCase {
    #if os(iOS)
    func testReadClaimsCoverBothSyntheticFilesAndReleaseAfterAnError() throws {
        let root = try sandbox()
        let page = root.appending(path: "page")
        let manifest = root.appending(path: "manifest")
        try Data([1]).write(to: page)
        try Data([2]).write(to: manifest)
        let caller = Thread.current
        XCTAssertThrowsError(try ICloudRecordingStore.withReadClaims(page: page, manifest: manifest) { raw, sidecar in
            XCTAssertTrue(Thread.current === caller)
            XCTAssertEqual(try Data(contentsOf: raw), Data([1]))
            XCTAssertEqual(try Data(contentsOf: sidecar), Data([2]))
            throw ArchiveOffloadError.changedCopy
        })
        try ICloudRecordingStore.withReadClaims(page: page, manifest: manifest) { _, _ in }
    }
    #endif
    private struct Policy: KeeperFilePolicy {
        var journalProtection: Data.WritingOptions { [] }
        func excludeFromBackup(_ directory: URL) throws {}
    }

    final class Drive: ArchiveCloudStore, @unchecked Sendable {
        var available = true
        var data = Data()
        var manifest = Data()
        var downloaded = false
        func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) { data = bytes; self.manifest = manifest }
        func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
            try body(data, manifest, { true })
        }
        func contentsOrRequestDownload(for entry: LedgerEntry) -> Data? { downloaded ? data : nil }
        func evictCachedPage(for entry: LedgerEntry) {}
    }

    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    #if os(iOS) || os(macOS)
    private func savedExport() throws -> (storage: KeeperStorageOffload, documents: URL, saved: URL) {
        let root = try sandbox()
        let keeper = try KeeperArchive(root: root.appending(path: "Archive"), protectedDataAvailable: true, policy: Policy())
        _ = try keeper.ingest(Data([16, 3, 40, 1, 50, 2, 8, 1]), device: UUID())
        let container = root.appending(path: "container")
        let saved = try keeper.export(documents: container.appending(path: "Documents"), staging: root.appending(path: "staging"))
        let alias = root.appending(path: "container-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: container)
        let storage = KeeperStorageOffload(library: keeper, store: nil, journalAllowsRemoval: { _ in true })
        return (storage, alias.appending(path: "Documents"), saved)
    }

    func testListAndDeleteExportThroughContainerAlias() throws {
        let (storage, documents, saved) = try savedExport()
        let selection = documents.appending(path: "Exports").appending(path: saved.lastPathComponent)
        XCTAssertEqual(try storage.exports(in: documents).map(\.path), [selection.path])
        try storage.deleteConfirmedExport(selection, documents: documents)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testDeletionThroughAliasRequiresExactManifest() throws {
        let (storage, documents, saved) = try savedExport()
        let extra = saved.appending(path: "ledger/unlisted")
        try Data([1]).write(to: extra)
        XCTAssertThrowsError(try storage.deleteConfirmedExport(saved, documents: documents)) {
            XCTAssertEqual($0 as? CoreError, .unsafePath)
        }
        XCTAssertEqual(try Data(contentsOf: extra), Data([1]))
        try FileManager.default.removeItem(at: extra)
        try storage.deleteConfirmedExport(saved, documents: documents)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testDeletionRefusesLinkInPlaceOfManifestFile() throws {
        let (storage, documents, saved) = try savedExport()
        let manifest = saved.appending(path: "raw-manifest.json")
        let original = try Data(contentsOf: manifest)
        let outside = documents.appending(path: "outside.json")
        try FileManager.default.moveItem(at: manifest, to: outside)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: outside)
        XCTAssertThrowsError(try storage.deleteConfirmedExport(saved, documents: documents)) {
            XCTAssertEqual($0 as? CoreError, .unsafePath)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    func testDeletionRefusesOutsideExportAndLinkedDirectories() throws {
        let (storage, documents, saved) = try savedExport()
        let files = FileManager.default
        let outside = documents.appending(path: saved.lastPathComponent)
        try files.copyItem(at: saved, to: outside)
        func assertRefused(_ candidate: URL) {
            XCTAssertThrowsError(try storage.deleteConfirmedExport(candidate, documents: documents)) {
                XCTAssertEqual($0 as? CoreError, .unsafePath)
            }
            XCTAssertTrue(files.fileExists(atPath: outside.path))
        }
        assertRefused(outside)
        let link = saved.deletingLastPathComponent().appending(path: saved.lastPathComponent + "-2")
        try files.createSymbolicLink(at: link, withDestinationURL: saved)
        assertRefused(link)
        XCTAssertTrue(files.fileExists(atPath: saved.path))

        let exports = documents.appending(path: "Exports")
        try files.moveItem(at: exports, to: documents.appending(path: "original-exports"))
        try files.createSymbolicLink(at: exports, withDestinationURL: documents)
        assertRefused(exports.appending(path: outside.lastPathComponent))
    }
    #endif

    func testCleanupOnlyRemovesGeneratedFilesInLRUOrderAndStaleStaging() throws {
        let root = try sandbox()
        let files = FileManager.default
        let now = Date()
        let cleanup = KeeperCacheCleanup(support: root)
        let cache = "Derived Audio/PendantAudio-test/"
        let staleJob = "ExportStaging/" + UUID().uuidString
        let liveJob = "ExportStaging/" + UUID().uuidString
        let orphanJob = "ExportStaging/" + UUID().uuidString
        let temp = cache + "." + UUID().uuidString + "-pcm2-16000.wav"
        let protectedPaths = ["Archive/raw/old.page", "Archive/raw/test.page", "Archive/ledger/a.json", "sync-journal.json",
                              "Archive/conflicts/a.page", "Transcript Library/index.json", "Exports/saved/a.wav",
                              cache + "index.json", cache + "user.m4a", liveJob + "/raw/test.page",
                              orphanJob + "/raw/last-copy.page"]
        let old = cache + "recording-old.wav"
        let recent = cache + "recording-new.m4a"
        for path in protectedPaths + [old, recent, staleJob + "/raw/test.page", temp] {
            let url = root.appendingPathComponent(path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 10).write(to: url)
        }
        for path in [old, temp, staleJob, orphanJob] {
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-90_000)], ofItemAtPath: root.appendingPathComponent(path).path)
        }
        try cleanup.trim(budget: 10, freeBytes: KeeperCacheCleanup.freeSpaceFloor, now: now)
        for path in [old, temp, staleJob] { XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent(path).path)) }
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent(recent).path))
        try cleanup.trim(budget: 1000, freeBytes: KeeperCacheCleanup.freeSpaceFloor - 10)
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent(recent).path))
        for path in protectedPaths { XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent(path).path), path) }
    }

    func testMaintenanceJournalCoverageAndBothExportModes() throws {
        let root = try sandbox()
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        let keeper = try KeeperArchive(root: root.appending(path: "Archive"), protectedDataAvailable: true, policy: Policy(), now: { old })
        let device = UUID()
        // StorageBuffer session 3, index 1, FlashPage timestamp 1 (fallback to capture day).
        let bytes = Data([16, 3, 40, 1, 50, 2, 8, 1])
        XCTAssertEqual(try keeper.ingest(bytes, device: device), .stored(1, audioSeconds: 0))
        let entry = try XCTUnwrap(keeper.storageEntries.first)
        let drive = Drive()
        let held = KeeperStorageOffload(library: keeper, store: drive, journalAllowsRemoval: { _ in false })
        try held.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        drive.available = false
        let storage = KeeperStorageOffload(library: keeper, store: drive, journalAllowsRemoval: { _ in true })
        try storage.runMaintenance(deadline: .distantFuture)
        XCTAssertEqual(try storage.usage().phoneBytes, bytes.count)
        drive.available = true
        try storage.runMaintenance(deadline: .distantPast)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try storage.runMaintenance(deadline: .distantFuture)
        let usage = try storage.usage()
        XCTAssertEqual(usage.cloudBytes, bytes.count)
        XCTAssertEqual(usage.phoneBytes, 0)
        let window = SyncWindow(oldest: 1, newest: 1, session: 3, freePages: 1, totalPages: 2)
        XCTAssertTrue(try keeper.remaining(in: OutstandingWindow(id: UUID(), peripheral: device, window: window,
                                                                gaps: [PageGap(first: 1, last: 1)])).isEmpty)
        let docs = root.appending(path: "Documents")
        let staging = root.appending(path: "ExportStaging")
        let partial = try keeper.export(documents: docs, staging: staging)
        func manifest(_ folder: URL) throws -> KeeperArchive.Manifest {
            try JSONDecoder().decode(KeeperArchive.Manifest.self, from: Data(contentsOf: folder.appending(path: "export-manifest.json")))
        }
        XCTAssertEqual(try manifest(partial).inICloudDrive, [.init(path: entry.rawPath, sha256: entry.sha256)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.appending(path: entry.rawPath).path))
        XCTAssertThrowsError(try keeper.export(documents: docs, staging: staging, complete: true))
        drive.downloaded = true
        let complete = try keeper.export(documents: docs, staging: staging, complete: true)
        XCTAssertNil(try manifest(complete).inICloudDrive)
        XCTAssertEqual(try Data(contentsOf: complete.appending(path: entry.rawPath)), bytes)
        drive.data = Data([9])
        XCTAssertThrowsError(try keeper.export(documents: docs, staging: staging, complete: true))
    }

    func testAutomaticDeletionJournalRetainsPendingAndUnconfirmedWindow() throws {
        let root = try sandbox()
        let keeper = try KeeperArchive(root: root.appending(path: "Archive"), protectedDataAvailable: true,
                                       policy: Policy(), now: { Date(timeIntervalSince1970: 1_600_000_000) })
        _ = try keeper.ingest(Data([16, 3, 40, 1, 50, 2, 8, 1]), device: UUID())
        let entry = try XCTUnwrap(keeper.storageEntries.first)
        let maintenance = KeeperStorageOffload(library: keeper, store: Drive(), journalAllowsRemoval: { _ in true })
        let folder = keeper.root.appending(path: "storage-freeing")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let intent: [String: Any] = ["id": id.uuidString, "oldest": 0, "newest": 5,
                                     "scope": ["device": entry.scope.device, "session": entry.scope.session, "epoch": entry.scope.epoch]]
        func write(_ value: [String: Any], name: String) throws {
            let data = try JSONSerialization.data(withJSONObject: value)
            let record = ["bytes": data.base64EncodedString(), "digest": archiveSHA256(data)]
            try JSONEncoder().encode(record).write(to: folder.appending(path: name))
        }
        try write(["ownerEnabled": true, "pending": intent], name: "state.json")
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        var other = intent
        other["oldest"] = 50
        other["newest"] = 90
        try write(["ownerEnabled": true, "pending": other], name: "state.json")
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try write(["ownerEnabled": false], name: "state.json")
        let outcome = id.uuidString + ".json"
        try write(["intent": intent, "confirmed": false], name: outcome)
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try write(["intent": other, "confirmed": false], name: outcome)
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try Data("{}".utf8).write(to: folder.appending(path: outcome))
        XCTAssertThrowsError(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try write(["intent": intent, "confirmed": true], name: outcome)
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNotNil(try keeper.archive.offloadedPage(entry))
    }

    private func writeJournal(_ value: [String: Any], name: String, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: value)
        let record = ["bytes": data.base64EncodedString(), "digest": archiveSHA256(data)]
        try JSONEncoder().encode(record).write(to: folder.appending(path: name))
    }

    // Audit 62c73a2: production maintenance keeps every raw page the Pendant may still hold. The next
    // sync would replay and restore it, restarting its verified age, so freeing could never start.
    func testProductionOffloadWaitsUntilThePendantReleasesThePage() throws {
        let root = try sandbox()
        let keeper = try KeeperArchive(root: root.appending(path: "Archive"), protectedDataAvailable: true,
                                       policy: Policy(), now: { Date(timeIntervalSince1970: 1_600_000_000) })
        _ = try keeper.ingest(Data([16, 3, 40, 1, 50, 2, 8, 1]), device: UUID())
        let entry = try XCTUnwrap(keeper.storageEntries.first)
        let maintenance = KeeperStorageOffload(library: keeper, store: Drive(), requirePendantRelease: true,
                                               journalAllowsRemoval: { _ in true })
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        let folder = keeper.root.appending(path: "storage-freeing")
        let recorder: [String: Any] = ["device": entry.scope.device, "epoch": entry.scope.epoch]
        try writeJournal(["ownerEnabled": true, "pendantOldest": [recorder, entry.index]], name: "state.json", in: folder)
        try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try writeJournal(["ownerEnabled": true, "pendantOldest": [recorder, entry.index + 1]], name: "state.json", in: folder)
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertNotNil(try keeper.archive.offloadedPage(entry))
    }

    // Audit 62c73a2: an unconfirmed outcome is reported while it holds offload, and a later complete
    // window from that recorder (recorded by the coordinator as reconciled) releases the hold.
    func testReconciledUnconfirmedOutcomeReleasesTheReportedOffloadHold() throws {
        let root = try sandbox()
        let keeper = try KeeperArchive(root: root.appending(path: "Archive"), protectedDataAvailable: true,
                                       policy: Policy(), now: { Date(timeIntervalSince1970: 1_600_000_000) })
        _ = try keeper.ingest(Data([16, 3, 40, 1, 50, 2, 8, 1]), device: UUID())
        let entry = try XCTUnwrap(keeper.storageEntries.first)
        let maintenance = KeeperStorageOffload(library: keeper, store: Drive(), journalAllowsRemoval: { _ in true })
        let folder = keeper.root.appending(path: "storage-freeing")
        let id = UUID()
        let intent: [String: Any] = ["id": id.uuidString, "oldest": 50, "newest": 90,
                                     "scope": ["device": entry.scope.device, "session": entry.scope.session, "epoch": entry.scope.epoch]]
        try writeJournal(["ownerEnabled": false], name: "state.json", in: folder)
        try writeJournal(["intent": intent, "confirmed": false], name: id.uuidString + ".json", in: folder)
        let notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertNotNil(notice)
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try writeJournal(["ownerEnabled": false, "reconciled": [UUID().uuidString]], name: "state.json", in: folder)
        XCTAssertNotNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertNil(try keeper.archive.offloadedPage(entry))
        try writeJournal(["ownerEnabled": false, "reconciled": [id.uuidString]], name: "state.json", in: folder)
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertNotNil(try keeper.archive.offloadedPage(entry))
    }
}
