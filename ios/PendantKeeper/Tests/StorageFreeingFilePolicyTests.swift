import Foundation
import XCTest
@testable import PendantKeeper
import PendantCore

private final class FlagFixture: BackupResourceFlags, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Bool] = [:]
    var reject: URL?

    func setExcluded(_ excluded: Bool, at url: URL) throws {
        let path = url.standardizedFileURL.path
        if reject?.standardizedFileURL.path == path { throw CoreError.storageFailure }
        lock.withLock { values[path] = excluded }
    }

    func value(_ url: URL) -> Bool? { lock.withLock { values[url.standardizedFileURL.path] } }
}

final class StorageFreeingFilePolicyTests: XCTestCase {
    func testJournalPreparationThroughAnAliasedParentKeepsRawArchiveEligible() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let real = root.appending(path: "real")
        let alias = root.appending(path: "alias")
        let support = real.appending(path: "Support")
        let raw = support.appending(path: "Archive/raw")
        try files.createDirectory(at: raw, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: real)
        let alternate = alias.appending(path: "Support")
        for (configured, journalParent) in [(support, alternate), (alternate, support)] {
            let flags = FlagFixture()
            let policy = KeeperArchiveBackupPolicy(support: configured, documents: real.appending(path: "Docs"), flags: flags)
            try SyncJournalStore.prepare(journalParent, policy: policy)
            XCTAssertEqual(flags.value(support), false)
            XCTAssertEqual(flags.value(raw), false)
            XCTAssertNotEqual(flags.value(alternate), true)
        }
    }

    func testJournalIsExcludedBeforeItsInodeIsPublished() throws {
        final class InodeFlags: BackupResourceFlags, @unchecked Sendable {
            let lock = NSLock()
            private var excluded = Set<UInt64>()
            func inode(_ path: URL) throws -> UInt64 {
                let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
                return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
            }
            func setExcluded(_ value: Bool, at url: URL) throws {
                let id = try inode(url)
                if value { _ = lock.withLock { excluded.insert(id) } }
            }
            func isExcluded(_ url: URL) throws -> Bool {
                let id = try inode(url)
                return lock.withLock { excluded.contains(id) }
            }
        }
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let flags = InodeFlags()
        let policy = KeeperArchiveBackupPolicy(support: support, documents: support, flags: flags)
        let journal = support.appending(path: "sync-journal.json")
        for value: UInt8 in [1, 2] {
            try policy.writeSyncMetadata(Data([value]), to: journal)
            XCTAssertTrue(try flags.isExcluded(journal))
            XCTAssertEqual(try Data(contentsOf: journal), Data([value]))
        }
    }

    func testUpgradeClearsInheritedExclusionsAndKeepsDerivedCachesExportsAndTrialStateExcluded() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support")
        let documents = root.appending(path: "Documents")
        let archive = support.appending(path: "Archive")
        let flags = FlagFixture()
        let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: flags)
        for name in ["raw", "ledger", "offload-index", "storage-freeing", "windows", "conflicts"] {
            let dir = archive.appending(path: name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try flags.setExcluded(true, at: dir)
        }
        try flags.setExcluded(true, at: support)
        try flags.setExcluded(true, at: archive)
        let page = archive.appending(path: "raw/legacy.page")
        let segment = archive.appending(path: "ledger/legacy.jsonl")
        let receipt = archive.appending(path: "offload-index/legacy.json")
        for file in [page, segment, receipt] {
            try Data([0]).write(to: file)
            try flags.setExcluded(true, at: file)
        }
        let assistant = support.appending(path: "Assistant Library")
        let assistantCache = support.appending(path: "Assistant Cache")
        let assistantFile = support.appending(path: "Assistant Library.json")
        try FileManager.default.createDirectory(at: assistant, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assistantCache, withIntermediateDirectories: true)
        try Data([0]).write(to: assistantFile)
        try flags.setExcluded(true, at: assistant)
        try policy.migrateExistingArchive()
        XCTAssertEqual(flags.value(assistant), false)
        XCTAssertEqual(flags.value(assistantCache), true)
        XCTAssertEqual(flags.value(assistantFile), true)
        XCTAssertEqual(flags.value(page), false)
        XCTAssertEqual(flags.value(segment), false)
        XCTAssertEqual(flags.value(receipt), false)
        // The real sync journal re-prepares this exact parent after every journal commit.
        try SyncJournalStore.prepare(support, policy: policy)
        for path in [support, archive, archive.appending(path: "raw"), archive.appending(path: "ledger"), archive.appending(path: "offload-index")] {
            XCTAssertEqual(flags.value(path), false, path.path)
        }
        for path in [archive.appending(path: "storage-freeing"), archive.appending(path: "conflicts"),
                     archive.appending(path: "windows"), support.appending(path: "Derived Audio"),
                     support.appending(path: "Transcript Library"), support.appending(path: "ExportStaging"),
                     documents.appending(path: "Exports")] {
            XCTAssertEqual(flags.value(path), true, path.path)
        }
        flags.reject = archive.appending(path: "raw")
        XCTAssertThrowsError(try policy.apply())
    }
}

/// Simulates another writer's durable replacement racing the policy's scan: when `vanishAt` first matches a flag
/// call, `vanishing` is renamed away, after the scan listed it. Like the device provider, flagging a path that no
/// longer exists throws "no such file".
private final class RacingFlags: BackupResourceFlags, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var fired = false
    private var paths: [String] = []
    let vanishing: URL
    let vanishAt: @Sendable (Int, URL) -> Bool

    init(vanishing: URL, vanishAt: @escaping @Sendable (Int, URL) -> Bool) {
        self.vanishing = vanishing
        self.vanishAt = vanishAt
    }

    var flagged: [String] { lock.withLock { paths } }
    var vanished: Bool { lock.withLock { fired } }

    func setExcluded(_ excluded: Bool, at url: URL) throws {
        let fire = lock.withLock { () -> Bool in
            count += 1
            paths.append(url.standardizedFileURL.path)
            guard !fired, vanishAt(count, url) else { return false }
            fired = true
            return true
        }
        if fire { try FileManager.default.removeItem(at: vanishing) }
        guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else { throw CocoaError(.fileNoSuchFile) }
    }
}

/// Runs each write inline, so a test observes its result at once.
private struct InlineWork: ArchiveWork {
    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        then(Result(catching: operation))
    }
}

private func racingRoot() throws -> (root: URL, support: URL, documents: URL) {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "PendantKeeper-" + UUID().uuidString)
    let support = root.appending(path: "Support")
    try FileManager.default.createDirectory(at: support.appending(path: "Archive/raw"), withIntermediateDirectories: true)
    return (root, support, root.appending(path: "Documents"))
}

/// The real backup policy with racing writers (review: Codex 2, Gemini G1). The support scan runs four cache-root
/// flags before it lists the support directory, so the fifth flag call is the first listed child.
final class BackupPolicyRaceTests: XCTestCase {
    func testJournalCommitToleratesATemporaryThatVanishesDuringTheSupportScan() throws {
        let (root, support, documents) = try racingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Another writer's temporary, renamed into place after the journal's scan listed it.
        let pending = support.appending(path: ".pending-" + UUID().uuidString)
        try Data([1]).write(to: pending)
        let flags = RacingFlags(vanishing: pending) { count, _ in count == 5 }
        let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: flags)
        let store = SyncJournalStore(directory: support, policy: policy)
        _ = try store.load()
        try store.recordDownloadsOnRecovery(.foundDownloadsOn, peripheral: UUID(), requestID: 1, detail: "synthetic")
        XCTAssertTrue(flags.vanished)
        XCTAssertEqual(store.journal.events.last?.action, .foundDownloadsOn)
        XCTAssertEqual(try SyncJournalStore(directory: support, policy: policy).load().events.last?.action, .foundDownloadsOn)
    }

    func testAnEntryThatStillExistsKeepsEveryCheck() throws {
        let (root, support, documents) = try racingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: support.appending(path: "link"), withDestinationURL: root)
        let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: RacingFlags(vanishing: root) { _, _ in false })
        XCTAssertThrowsError(try policy.apply()) { XCTAssertEqual($0 as? CoreError, .unsafePath) }
    }

    @MainActor
    func testDiagnosticsWriteNeverScansSupportOrArchiveAndToleratesAJournalTemporary() async throws {
        let (root, support, documents) = try racingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // The journal's temporary vanishes while the diagnostics write runs.
        let pending = support.appending(path: ".pending-" + UUID().uuidString)
        try Data([1]).write(to: pending)
        let flags = RacingFlags(vanishing: pending) { count, _ in count == 1 }
        let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: flags)
        let store = KeeperDiagnosticsStore(directory: support, policy: policy, work: InlineWork())
        store.recordQuietStorageFreeing("Synthetic notice")
        XCTAssertNil(store.problem)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.file.path))
        let folder = store.folder.standardizedFileURL.path
        XCTAssertFalse(flags.flagged.isEmpty)
        XCTAssertTrue(flags.flagged.allSatisfy { $0.hasPrefix(folder) }, "\(flags.flagged)")
        // Its temporaries never appear in the support directory that the journal scans.
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: support.path).contains { $0.hasPrefix(".pending-") })

        // The reverse: a journal commit while a diagnostics temporary in the support directory vanishes.
        let stale = support.appending(path: ".pending-" + UUID().uuidString)
        try Data([2]).write(to: stale)
        let journalFlags = RacingFlags(vanishing: stale) { count, _ in count == 5 }
        let journal = SyncJournalStore(directory: support,
                                       policy: KeeperArchiveBackupPolicy(support: support, documents: documents, flags: journalFlags))
        _ = try journal.load()
        try journal.recordDownloadsOnRecovery(.foundDownloadsOn, peripheral: UUID(), requestID: 2, detail: "synthetic")
        XCTAssertTrue(journalFlags.vanished)
    }

    func testArchiveMigrationToleratesTemporariesThatVanishDuringItsScans() throws {
        for inArchive in [false, true] {
            let (root, support, documents) = try racingRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let archive = support.appending(path: "Archive")
            let pending = (inArchive ? archive : support).appending(path: ".pending-" + UUID().uuidString)
            try Data([1]).write(to: pending)
            let archivePath = archive.standardizedFileURL.path
            let flags = RacingFlags(vanishing: pending) { count, url in
                inArchive ? url.deletingLastPathComponent().standardizedFileURL.path == archivePath : count == 5
            }
            let policy = KeeperArchiveBackupPolicy(support: support, documents: documents, flags: flags)
            try policy.migrateExistingArchive()
            XCTAssertTrue(flags.vanished, "in archive: \(inArchive)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        }
    }
}
