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
