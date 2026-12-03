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
        /// Runs inside the snapshot, after the upload is confirmed and before the receipt and unlink.
        var duringSnapshot: () throws -> Void = {}
        func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) { data = bytes; self.manifest = manifest }
        func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
            try duringSnapshot()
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

    // MARK: Offload release rules (PR 9 redesign)

    /// 2020-09-13: far older than any offload age. Pages carry timestamp 1, so their day folder is the capture day.
    private static let oldDay = Date(timeIntervalSince1970: 1_600_000_000)

    private func oldArchive(root: URL? = nil) throws -> KeeperArchive {
        try KeeperArchive(root: root ?? sandbox().appending(path: "Archive"), protectedDataAvailable: true,
                          policy: Policy(), now: { Self.oldDay })
    }

    private func page(_ index: UInt8) -> Data { Data([16, 3, 40, index, 50, 2, 8, 1]) }

    private func entry(_ keeper: KeeperArchive, _ device: UUID, _ index: UInt32) throws -> LedgerEntry {
        try XCTUnwrap(keeper.storageEntries.first { $0.scope.device == device.uuidString && $0.index == index })
    }

    private func production(_ keeper: KeeperArchive, drive: Drive = Drive()) -> KeeperStorageOffload {
        KeeperStorageOffload(library: keeper, store: drive, requirePendantRelease: true, journalAllowsRemoval: { _ in true })
    }

    private func json(_ scope: PageScope) -> [String: Any] {
        ["device": scope.device, "session": scope.session, "epoch": scope.epoch]
    }

    private func offloaded(_ keeper: KeeperArchive, _ entry: LedgerEntry) throws -> Bool {
        try keeper.archive.offloadedPage(entry) != nil
    }

    // R1: production maintenance keeps a raw page until Keeper itself confirmed freeing it from its
    // Pendant, however old it is. A recorder "floor" written by an unmerged build of this PR releases nothing.
    func testProductionOffloadWaitsForKeeperConfirmedFreeing() throws {
        let keeper = try oldArchive()
        let device = UUID()
        for index: UInt8 in [1, 2] { _ = try keeper.ingest(page(index), device: device) }
        let first = try entry(keeper, device, 1)
        let second = try entry(keeper, device, 2)
        let maintenance = production(keeper)
        let notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertTrue(notice?.contains("2 old pages stay on this iPhone until Keeper frees them") == true, notice ?? "")
        XCTAssertFalse(try offloaded(keeper, first))
        let folder = keeper.root.appending(path: "storage-freeing")
        let recorder: [String: Any] = ["device": device.uuidString, "epoch": KeeperArchive.epoch]
        try writeJournal(["ownerEnabled": true, "pendantOldest": [recorder, 3]], name: "state.json", in: folder)
        _ = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, first))
        XCTAssertFalse(try offloaded(keeper, second))
        try writeJournal(["ownerEnabled": true, "confirmedThrough": [json(first.scope), 1]], name: "state.json", in: folder)
        let after = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertTrue(try offloaded(keeper, first))
        XCTAssertFalse(try offloaded(keeper, second))
        XCTAssertTrue(after?.contains("1 old page stays on this iPhone") == true, after ?? "")
    }

    // Holds are per recorder. A lost Pendant's redelivery hold or unconfirmed outcome keeps only its own
    // pages, never its replacement's, and the notice names the way out.
    func testHoldsBlockOnlyTheirOwnRecorder() throws {
        let keeper = try oldArchive()
        let lost = UUID()
        let replacement = UUID()
        _ = try keeper.ingest(page(1), device: lost)
        _ = try keeper.ingest(page(1), device: replacement)
        let old = try entry(keeper, lost, 1)
        let new = try entry(keeper, replacement, 1)
        let folder = keeper.root.appending(path: "storage-freeing")
        let confirmed: [Any] = [json(old.scope), 1, json(new.scope), 1]
        try writeJournal(["ownerEnabled": true, "confirmedThrough": confirmed,
                          "redelivered": [["scope": json(old.scope), "through": 1, "lowest": 1]]], name: "state.json", in: folder)
        let maintenance = production(keeper)
        var notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertTrue(try offloaded(keeper, new))
        XCTAssertFalse(try offloaded(keeper, old))
        XCTAssertTrue(notice?.contains("again") == true && notice?.contains("forget it") == true, notice ?? "")
        let id = UUID()
        let intent: [String: Any] = ["id": id.uuidString, "oldest": 2, "newest": 5, "scope": json(old.scope)]
        try writeJournal(["intent": intent, "confirmed": false], name: id.uuidString + ".json", in: folder)
        try writeJournal(["ownerEnabled": true, "confirmedThrough": confirmed], name: "state.json", in: folder)
        notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, old))
        XCTAssertTrue(notice?.contains("not confirmed") == true, notice ?? "")
        try writeJournal(["ownerEnabled": true, "confirmedThrough": confirmed, "reconciled": [id.uuidString]],
                         name: "state.json", in: folder)
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertTrue(try offloaded(keeper, old))
    }

    // R2: "Forget this Pendant" releases that recorder's pages without a confirmation and settles its
    // holds for offload. Other recorders are unaffected. The pending request still holds every page.
    func testForgettingARecorderReleasesItsPagesAndSettlesItsHolds() throws {
        let keeper = try oldArchive()
        let lost = UUID()
        let kept = UUID()
        for index: UInt8 in [1, 2] { _ = try keeper.ingest(page(index), device: lost) }
        _ = try keeper.ingest(page(1), device: kept)
        let first = try entry(keeper, lost, 1)
        let folder = keeper.root.appending(path: "storage-freeing")
        let id = UUID()
        let intent: [String: Any] = ["id": id.uuidString, "oldest": 1, "newest": 2, "scope": json(first.scope)]
        try writeJournal(["intent": intent, "confirmed": false], name: id.uuidString + ".json", in: folder)
        try writeJournal(["ownerEnabled": true, "confirmedThrough": [json(first.scope), 0],
                          "redelivered": [["scope": json(first.scope), "through": 0, "lowest": 0]]], name: "state.json", in: folder)
        let maintenance = production(keeper)
        _ = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, first))
        let pending: [String: Any] = ["id": UUID().uuidString, "oldest": 1, "newest": 2, "scope": json(first.scope)]
        try writeJournal(["ownerEnabled": true, "pending": pending], name: "state.json", in: folder)
        try keeper.forget(lost.uuidString)
        XCTAssertTrue(try maintenance.runMaintenance(deadline: .distantFuture)?.contains("is checked") == true)
        XCTAssertFalse(try offloaded(keeper, first))
        try writeJournal(["ownerEnabled": true, "confirmedThrough": [json(first.scope), 0],
                          "redelivered": [["scope": json(first.scope), "through": 0, "lowest": 0]]], name: "state.json", in: folder)
        let notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertTrue(try offloaded(keeper, first))
        XCTAssertTrue(try offloaded(keeper, entry(keeper, lost, 2)))
        XCTAssertFalse(try offloaded(keeper, entry(keeper, kept, 1)))
        XCTAssertTrue(notice?.contains("1 old page stays") == true, notice ?? "")
        XCTAssertEqual(keeper.summary().forgotten, [lost.uuidString])
    }

    // A device-backup restore keeps offload-index but not the storage-freeing journal. The Forget marker
    // lives in offload-index, so a restored iPhone still knows the owner forgot that Pendant.
    func testForgetSurvivesARestoreWithoutTheStorageFreeingJournal() throws {
        let root = try sandbox().appending(path: "Archive")
        let lost = UUID()
        do {
            let writer = try oldArchive(root: root)
            _ = try writer.ingest(page(1), device: lost)
            try writer.forget(lost.uuidString)
            writer.archive.close()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "offload-index/forgotten/\(lost.uuidString).json").path))
        try? FileManager.default.removeItem(at: root.appending(path: "storage-freeing"))
        let keeper = try oldArchive(root: root)
        XCTAssertNil(try production(keeper).runMaintenance(deadline: .distantFuture))
        XCTAssertTrue(try offloaded(keeper, entry(keeper, lost, 1)))
    }

    // Switching back to a forgotten Pendant with the same UUID: it is tracked again before its first page
    // is archived, the page offloaded under R2 comes back to the phone, and nothing of it leaves again
    // until Keeper frees it from that Pendant.
    func testForgottenRecorderDeliveringAgainIsTrackedBeforeThePageIsArchived() throws {
        let keeper = try oldArchive()
        let device = UUID()
        _ = try keeper.ingest(page(1), device: device)
        let first = try entry(keeper, device, 1)
        try keeper.forget(device.uuidString)
        let maintenance = production(keeper)
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertTrue(try offloaded(keeper, first))
        XCTAssertEqual(try keeper.ingest(page(1), device: device), .restored(1))
        XCTAssertFalse(try keeper.archive.isRecorderForgotten(device.uuidString))
        XCTAssertEqual(keeper.summary().rememberedAgain, [device.uuidString])
        XCTAssertEqual(keeper.summary().forgotten, [])
        _ = try keeper.ingest(page(2), device: device)
        let notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, first))
        XCTAssertFalse(try offloaded(keeper, entry(keeper, device, 2)))
        XCTAssertTrue(notice?.contains("2 old pages stay") == true, notice ?? "")
    }

    // An R2 release ends the moment its recorder is tracked again, even in the middle of an upload.
    func testRememberingDuringAnUploadStopsTheR2Unlink() throws {
        let keeper = try oldArchive()
        let device = UUID()
        _ = try keeper.ingest(page(1), device: device)
        let first = try entry(keeper, device, 1)
        try keeper.forget(device.uuidString)
        let drive = Drive()
        drive.duringSnapshot = { try keeper.remember(device.uuidString) }
        _ = try production(keeper, drive: drive).runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keeper.root.appending(path: first.rawPath).path))
    }

    // A real repair: an older Keeper committed an empty payload, and a valid copy of the same page later
    // took the repair route. It follows R1 and R2 for its live scope. The preserved empty copy is same-index
    // evidence, which keeps the page on the phone, and maintenance says so instead of staying silent.
    func testRepairedPageFollowsItsLiveScopeAndEvidenceKeepsItWithANotice() throws {
        let root = try sandbox().appending(path: "Archive")
        let device = UUID()
        let live = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.epoch)
        do {
            let writer = try oldArchive(root: root)
            try writer.archive.capture(storageBuffer: Data([16, 3, 40, 1]), scope: live, index: 1, day: "2020-09-13")
            writer.archive.close()
        }
        let keeper = try oldArchive(root: root)
        XCTAssertEqual(try keeper.ingest(page(1), device: device), .stored(1, audioSeconds: 0))
        let repaired = try entry(keeper, device, 1)
        XCTAssertEqual(repaired.scope.epoch, KeeperArchive.repairEpoch)
        XCTAssertEqual(keeper.summary().unverifiedFiles, 1)
        let maintenance = production(keeper)
        var notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertTrue(notice?.contains("until Keeper frees") == true, notice ?? "")
        try writeJournal(["ownerEnabled": true, "confirmedThrough": [json(live), 1]], name: "state.json",
                         in: keeper.root.appending(path: "storage-freeing"))
        notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, repaired))
        XCTAssertTrue(notice?.contains("review evidence") == true, notice ?? "")
        try keeper.forget(device.uuidString)
        notice = try maintenance.runMaintenance(deadline: .distantFuture)
        XCTAssertFalse(try offloaded(keeper, repaired))
        XCTAssertTrue(notice?.contains("review evidence") == true, notice ?? "")
    }
}
