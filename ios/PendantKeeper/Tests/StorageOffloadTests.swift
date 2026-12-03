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

    // MARK: Recorders no sync can reach (PR 9 follow-up)

    private static let oldDay = Date(timeIntervalSince1970: 1_600_000_000)

    /// A synthetic archive whose capture clock the test moves. Pages carry timestamp 1, so each page's
    /// day folder is the capture day.
    private func clockedArchive() throws -> (KeeperArchive, (Date) -> Void) {
        final class Clock: @unchecked Sendable { var date = StorageOffloadTests.oldDay }
        let clock = Clock()
        let keeper = try KeeperArchive(root: sandbox().appending(path: "Archive"), protectedDataAvailable: true,
                                       policy: Policy(), now: { clock.date })
        return (keeper, { clock.date = $0 })
    }

    private func page(_ index: UInt8) -> Data { Data([16, 3, 40, index, 50, 2, 8, 1]) }

    private func entry(_ keeper: KeeperArchive, _ device: UUID, _ index: UInt32) throws -> LedgerEntry {
        try XCTUnwrap(keeper.storageEntries.first { $0.scope.device == device.uuidString && $0.index == index })
    }

    private func production(_ keeper: KeeperArchive) -> KeeperStorageOffload {
        KeeperStorageOffload(library: keeper, store: Drive(), requirePendantRelease: true, journalAllowsRemoval: { _ in true })
    }

    private func daysAgo(_ days: Double) -> Date { Date().addingTimeInterval(-days * 86_400) }

    // A device-backup restore brings back raw pages and the ledger but not the storage-freeing journal
    // or the sync journal, and CoreBluetooth names the same Pendant with a new UUID. No sync can deliver
    // an old-UUID page again, so it moves to iCloud Drive once it passes the offload age.
    func testRestoredArchiveOffloadsOldPagesOfARecorderNoSyncCanReach() throws {
        let (keeper, setDate) = try clockedArchive()
        let previous = UUID()
        _ = try keeper.ingest(page(1), device: previous)
        // A recorder with a recent page synced recently, even with no journal record of it.
        let recent = UUID()
        _ = try keeper.ingest(page(1), device: recent)
        setDate(Date())
        _ = try keeper.ingest(page(2), device: recent)
        let maintenance = production(keeper)
        // Without the sync journal's view of the recorders in use, nothing counts as inactive.
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture))
        XCTAssertNil(try keeper.archive.offloadedPage(entry(keeper, previous, 1)))
        // The restored iPhone remembers the Pendant under its new UUID.
        var journal = SyncJournal()
        let renamed = UUID()
        journal.pendant = RememberedPendant(id: renamed, name: "Pendant")
        journal.events = [JournalEvent(action: .rememberedPendant, sync: nil, peripheral: renamed, date: Date())]
        let activity = try XCTUnwrap(RecorderActivity(journal: journal))
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity))
        XCTAssertNotNil(try keeper.archive.offloadedPage(entry(keeper, previous, 1)))
        XCTAssertNil(try keeper.archive.offloadedPage(entry(keeper, recent, 1)))
        XCTAssertNil(try keeper.archive.offloadedPage(entry(keeper, recent, 2)))
    }

    // A lost or broken Pendant is replaced. Its pages move once it is no longer the Pendant in use and
    // has not synced for the offload age. While it is still remembered, the owner is told why they stay.
    func testLostPendantPagesOffloadOnceItIsNoLongerInUse() throws {
        let (keeper, _) = try clockedArchive()
        let lost = UUID()
        _ = try keeper.ingest(page(1), device: lost)
        let old = try entry(keeper, lost, 1)
        let maintenance = production(keeper)
        let silent = RecorderActivity(current: [lost], lastSeen: [lost: daysAgo(60)])
        let notice = try maintenance.runMaintenance(deadline: .distantFuture, activity: silent)
        XCTAssertTrue(notice?.contains("waiting for your Pendant") == true, notice ?? "")
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        // Replaced, but the old Pendant synced three days ago: it may sync again, so its pages stay. No notice.
        let replacement = UUID()
        let switched = RecorderActivity(current: [replacement], lastSeen: [lost: daysAgo(3), replacement: Date()])
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: switched))
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        // A date kept from journal trimming counts as a sync.
        var journal = SyncJournal()
        journal.pendant = RememberedPendant(id: replacement, name: "Replacement")
        journal.recorderLastSeen = [lost: daysAgo(3)]
        journal.history = [SyncOutcome(id: UUID(), peripheral: lost, window: nil, started: daysAgo(61),
                                       finished: daysAgo(60), result: .complete)]
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: RecorderActivity(journal: journal)))
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        journal.recorderLastSeen = nil
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: RecorderActivity(journal: journal)))
        XCTAssertNotNil(try keeper.archive.offloadedPage(old))
    }

    // The Pendant in use still gets only the release boundary, however long ago its page was recorded.
    // So does the recorder of an unfinished sync, and a journal that can't name that recorder blocks all.
    func testRecorderInUseStaysGatedUntilThePendantReleasesThePage() throws {
        let (keeper, _) = try clockedArchive()
        let device = UUID()
        _ = try keeper.ingest(page(1), device: device)
        let old = try entry(keeper, device, 1)
        let maintenance = production(keeper)
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture,
                                                    activity: RecorderActivity(current: [device], lastSeen: [device: Date()])))
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        var journal = SyncJournal()
        journal.active = SyncRecord(id: UUID(), peripheral: device, window: nil, started: daysAgo(90), batchMayBeActive: true)
        let unfinished = try XCTUnwrap(RecorderActivity(journal: journal))
        XCTAssertEqual(unfinished.current, [device])
        _ = try maintenance.runMaintenance(deadline: .distantFuture, activity: unfinished)
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        journal.active = SyncRecord(id: UUID(), peripheral: nil, window: nil, started: Date(), batchMayBeActive: true)
        XCTAssertNil(RecorderActivity(journal: journal))
        let recorder: [String: Any] = ["device": old.scope.device, "epoch": old.scope.epoch]
        try writeJournal(["ownerEnabled": true, "pendantOldest": [recorder, old.index + 1]], name: "state.json",
                         in: keeper.root.appending(path: "storage-freeing"))
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture,
                                                    activity: RecorderActivity(current: [device], lastSeen: [device: Date()])))
        XCTAssertNotNil(try keeper.archive.offloadedPage(old))
    }

    // An inactive recorder's pages still wait for a redelivery hold, an unconfirmed outcome, and an
    // unobserved latest window that contradicts the journal.
    func testInactiveRecorderPagesStillHonorEveryJournalHold() throws {
        let (keeper, _) = try clockedArchive()
        let gone = UUID()
        _ = try keeper.ingest(page(1), device: gone)
        let old = try entry(keeper, gone, 1)
        let maintenance = production(keeper)
        let activity = RecorderActivity(current: [UUID()])
        let folder = keeper.root.appending(path: "storage-freeing")
        let scope: [String: Any] = ["device": old.scope.device, "session": old.scope.session, "epoch": old.scope.epoch]
        try writeJournal(["ownerEnabled": true, "redelivered": [["scope": scope, "through": 1, "lowest": 1]]],
                         name: "state.json", in: folder)
        XCTAssertTrue(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity)?.contains("again") == true)
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        let id = UUID()
        let intent: [String: Any] = ["id": id.uuidString, "oldest": 0, "newest": 5, "scope": scope]
        try writeJournal(["ownerEnabled": false], name: "state.json", in: folder)
        try writeJournal(["intent": intent, "confirmed": false], name: id.uuidString + ".json", in: folder)
        XCTAssertTrue(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity)?.contains("not confirmed") == true)
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        try writeJournal(["intent": intent, "confirmed": true], name: id.uuidString + ".json", in: folder)
        // Keeper confirmed freeing page 0, which releases nothing above it.
        try writeJournal(["ownerEnabled": false, "confirmedThrough": [scope, 0]], name: "state.json", in: folder)
        // Its latest sync, unseen by the coordinator, reported a page at or below that confirmed boundary.
        let regressed = UnobservedSyncWindow(recorder: gone, window: SyncWindow(oldest: 0, newest: 9, session: 3,
                                                                              freePages: 1, totalPages: 10))
        XCTAssertNotNil(try maintenance.runMaintenance(deadline: .distantFuture, unobserved: [regressed], activity: activity))
        XCTAssertNil(try keeper.archive.offloadedPage(old))
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity))
        XCTAssertNotNil(try keeper.archive.offloadedPage(old))
    }

    // A repair-route page (a valid copy that replaced an empty payload an older Keeper committed) is the
    // same physical page of the same recorder. It follows that recorder's release boundary and activity.
    func testRepairRoutePagesFollowTheirRecordersBoundaryAndActivity() throws {
        let (writer, _) = try clockedArchive()
        let inUse = UUID()
        let gone = UUID()
        for device in [inUse, gone] {
            let scope = try PageScope(device: device.uuidString, session: 3, epoch: KeeperArchive.repairEpoch)
            try writer.archive.capture(storageBuffer: page(1), scope: scope, index: 1, day: "2020-09-13")
        }
        writer.archive.close()
        // Relaunch indexes the repair-route pages.
        let keeper = try KeeperArchive(root: writer.root, protectedDataAvailable: true, policy: Policy(), now: { Self.oldDay })
        let repaired = try entry(keeper, inUse, 1)
        let orphan = try entry(keeper, gone, 1)
        XCTAssertEqual(repaired.scope.epoch, KeeperArchive.repairEpoch)
        let maintenance = production(keeper)
        let activity = RecorderActivity(current: [inUse], lastSeen: [inUse: Date()])
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity))
        XCTAssertNil(try keeper.archive.offloadedPage(repaired))
        XCTAssertNotNil(try keeper.archive.offloadedPage(orphan))
        let recorder: [String: Any] = ["device": inUse.uuidString, "epoch": KeeperArchive.epoch]
        try writeJournal(["ownerEnabled": true, "pendantOldest": [recorder, 2]], name: "state.json",
                         in: keeper.root.appending(path: "storage-freeing"))
        XCTAssertNil(try maintenance.runMaintenance(deadline: .distantFuture, activity: activity))
        XCTAssertNotNil(try keeper.archive.offloadedPage(repaired))
    }

    // Trimming the sync journal keeps the date each dropped recorder was last seen.
    func testJournalTrimmingKeepsWhenEachRecorderWasLastSeen() throws {
        let directory = try sandbox()
        let store = SyncJournalStore(directory: directory, policy: Policy())
        let dropped = UUID()
        let seen = daysAgo(5)
        var journal = SyncJournal()
        journal.events = [JournalEvent(action: .rememberedPendant, sync: nil, peripheral: dropped, date: seen)]
            + Array(repeating: JournalEvent(action: .completed, sync: nil, peripheral: nil, date: Date()),
                    count: SyncJournal.eventLimit - 1)
        try JSONEncoder.keeper.encode(journal).write(to: store.file)
        XCTAssertNil(try store.load().recorderLastSeen)
        try store.remember(RememberedPendant(id: UUID(), name: "Replacement"))
        XCTAssertFalse(store.journal.events.contains { $0.peripheral == dropped })
        let kept = try XCTUnwrap(store.journal.recorderLastSeen?[dropped])
        XCTAssertEqual(kept.timeIntervalSince1970, seen.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(RecorderActivity(journal: store.journal)).lastSeen[dropped].map {
            $0.timeIntervalSince1970 } ?? 0, seen.timeIntervalSince1970, accuracy: 1)
    }
}
