import Foundation
import PendantCore

/// Only the two app-owned staging namespaces and the audio renderer's products are disposable.
struct KeeperCacheCleanup {
    static let budget = 1_000_000_000
    static let freeSpaceFloor = 2_000_000_000
    let support: URL

    private func children(_ directory: URL) throws -> [URL] {
        guard directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().path else {
            throw CoreError.unsafePath
        }
        do { return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    // An interrupted export may be the last readable copy if a primary disappeared later.
    // Keep the whole staging job if any original or recovery payload lacks a matching source.
    private func canDiscardStagedFile(_ file: URL, job: URL) throws -> Bool {
        let path = String(file.path.dropFirst(job.path.count + 1))
        if ["ledger/ledger.jsonl", "raw-manifest.json", "export-manifest.json", "sync-journal.json",
            "recovery/unconfirmed-evidence-receipts.json"].contains(path) { return true }
        let sourcePath: String
        if ["evidence/unverified/", "evidence/conflicts/", "evidence/quarantine/"].contains(where: path.hasPrefix) {
            sourcePath = String(path.dropFirst("evidence/".count))
        } else if ["raw/", "recovery/pending/", "offload-index/interrupted/", "windows/"].contains(where: path.hasPrefix) {
            sourcePath = path
        } else { return false }
        let source = support.appending(path: "Archive").appending(path: sourcePath)
        guard source.path == source.resolvingSymlinksInPath().path, FileManager.default.fileExists(atPath: source.path),
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return false }
        return FileManager.default.contentsEqual(atPath: source.path, andPath: file.path)
    }

    @discardableResult
    func trim(budget: Int = budget, freeBytes: Int, now: Date = Date(), deadline: Date = .distantFuture,
              shouldContinue: () -> Bool = { !Task.isCancelled }) throws -> Int {
        let files = FileManager.default
        let stale = now.addingTimeInterval(-86_400)
        var freed = 0
        var cached: [(url: URL, size: Int, lastUse: Date)] = []
        for dir in try children(support.appending(path: "Derived Audio")) where dir.lastPathComponent.hasPrefix("PendantAudio-") {
            guard try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                  dir.standardizedFileURL.path == dir.resolvingSymlinksInPath().path else { continue }
            for file in try children(dir) {
                guard Date() < deadline, shouldContinue() else { return freed }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                                               .contentModificationDateKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, let modified = values.contentModificationDate else { continue }
                let name = file.lastPathComponent
                let audio = ["m4a", "wav", "ogg"].contains(file.pathExtension)
                if audio || file.pathExtension == "tmp", name.hasPrefix("."), UUID(uuidString: String(name.dropFirst().prefix(36))) != nil {
                    if modified < stale { try files.removeItem(at: file); freed += size }
                } else if audio, name.hasPrefix("recording-") {
                    // RecordingExport updates this timestamp on every cache hit, including sharing.
                    cached.append((file, size, modified))
                }
            }
        }
        jobs: for directory in try children(support.appending(path: "ExportStaging")) {
            guard Date() < deadline, shouldContinue() else { return freed }
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            if UUID(uuidString: directory.lastPathComponent) != nil, values.isDirectory == true,
               values.isSymbolicLink == false, let modified = values.contentModificationDate, modified < stale {
                // Export and maintenance are serialized by Keeper's archive queue.
                var size = 0
                var error: Error?
                guard let walk = files.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                  errorHandler: { _, failure in error = failure; return false }) else {
                    throw CoreError.storageFailure
                }
                for case let item as URL in walk {
                    guard Date() < deadline, shouldContinue() else { return freed }
                    let info = try item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                    guard info.isSymbolicLink == false else { continue jobs }
                    if info.isDirectory == true { continue }
                    guard info.isRegularFile == true, try canDiscardStagedFile(item, job: directory) else { continue jobs }
                    size += info.fileSize ?? 0
                }
                if let error { throw error }
                try files.removeItem(at: directory)
                freed += size
            }
        }
        var total = cached.reduce(0) { $0 + $1.size }
        for file in cached.sorted(by: { ($0.lastUse, $0.url.path) < ($1.lastUse, $1.url.path) }) {
            guard Date() < deadline, shouldContinue(), total > max(0, budget) || freed < Self.freeSpaceFloor - freeBytes else { break }
            try files.removeItem(at: file.url)
            freed += file.size
            total -= file.size
        }
        return freed
    }
}

struct KeeperStorageUsage: Sendable {
    var phoneBytes = 0
    var cloudBytes = 0
    var available = false
    var phoneBytesIncomplete = false
    var cloudFolderName: String? = nil
    var isUserPickedFolder = false
}

struct KeeperMaintenanceOutcome: Sendable, Equatable {
    var checked = 0
    var total = 0
    var offloaded = 0
    var awaitingUpload = 0
}

// Read-only projection of StorageFreeingCoordinator's digest-wrapped journal. The deletion
// coordinator owns all transitions. One snapshot spans a maintenance pass on the host's exclusive lane.
private struct DeletionJournalHolds {
    struct Intent: Decodable {
        let id: UUID
        let scope: PageScope
        let oldest: UInt32
        let newest: UInt32
    }
    struct State: Decodable { let ownerEnabled: Bool; let pending: Intent? }
    struct Outcome: Decodable { let intent: Intent; let confirmed: Bool }
    struct Record: Decodable { let bytes: Data; let digest: String }

    let stateURL: URL
    let snapshot: Data?
    var held: [Intent] = []

    init(root: URL) throws {
        let directory = root.appending(path: "storage-freeing")
        stateURL = directory.appending(path: "state.json")
        snapshot = try Self.read(stateURL)
        if let snapshot, let intent = try Self.decode(State.self, snapshot).pending { held.append(intent) }
        let children: [URL]
        do { children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        if snapshot == nil, children.contains(where: { ![".lock", "ages"].contains($0.lastPathComponent) }) {
            throw CoreError.corruptLedger
        }
        for child in children where child.pathExtension == "json" && child.lastPathComponent != "state.json" {
            if child.lastPathComponent.hasPrefix("review-") { continue } // Human-readable diagnostic only.
            guard snapshot != nil, let id = UUID(uuidString: child.deletingPathExtension().lastPathComponent),
                  let bytes = try Self.read(directory.appending(path: child.lastPathComponent)) else { throw CoreError.corruptLedger }
            let outcome = try Self.decode(Outcome.self, bytes)
            guard outcome.intent.id == id else { throw CoreError.corruptLedger }
            if !outcome.confirmed { held.append(outcome.intent) }
        }
        guard held.allSatisfy({ $0.oldest <= $0.newest }) else { throw CoreError.corruptLedger }
    }

    private static func read(_ url: URL) throws -> Data? {
        guard url.path == url.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CoreError.unsafePath }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard archiveSHA256(record.bytes) == record.digest else { throw CoreError.corruptLedger }
        return try JSONDecoder().decode(type, from: record.bytes)
    }

    func permitsRemoval() throws -> Bool {
        guard held.isEmpty else { return false }
        // A new intent or reconciliation after enumeration invalidates the pass, including at final unlink.
        return try Self.read(stateURL) == snapshot
    }
}

/// Call on the same serial queue as export and journal writes. The supplied journal
/// check uses the deletion lane's current state; an indeterminate state must throw.
struct KeeperStorageOffload: Sendable {
    static let retentionKey = "keeper.storage.retentionDays"
    static let defaultRetentionDays = 7
    private let library: KeeperArchive
    private let store: (any ArchiveCloudStore)?
    private let journalAllowsRemoval: @Sendable (LedgerEntry) throws -> Bool

    init(library: KeeperArchive, store: (any ArchiveCloudStore)?, journalAllowsRemoval: @escaping @Sendable (LedgerEntry) throws -> Bool) {
        self.library = library
        self.store = store
        self.journalAllowsRemoval = journalAllowsRemoval
        library.archive.setOffloadStore(store)
    }

    init(library: KeeperArchive) {
        #if os(iOS)
        let drive: (any ArchiveCloudStore)? = ICloudRecordingStore(support: library.root.deletingLastPathComponent())
        #else
        let drive: (any ArchiveCloudStore)? = nil
        #endif
        self.init(library: library, store: drive) { _ in
            switch try library.archive.ackTrialDisposition() {
            case .none, .confirmed: return true
            case .pending, .abandoned: return false
            }
        }
    }

    @discardableResult
    func runMaintenance(deadline: Date, shouldContinue: () -> Bool = { !Task.isCancelled },
                        onProgress: (@Sendable (KeeperMaintenanceOutcome) -> Void)? = nil) throws -> KeeperMaintenanceOutcome {
        try library.checkReady()
        let support = library.root.deletingLastPathComponent()
        let disk = try FileManager.default.attributesOfFileSystem(forPath: support.path)
        guard let free = disk[.systemFreeSize] as? NSNumber else { throw CoreError.storageFailure }
        try KeeperCacheCleanup(support: support).trim(freeBytes: free.intValue, deadline: deadline, shouldContinue: shouldContinue)
        var outcome = KeeperMaintenanceOutcome()
        guard Date() < deadline, shouldContinue(), store?.available == true else { return outcome }
        let deletion = try DeletionJournalHolds(root: library.root)
        guard try deletion.permitsRemoval() else { return outcome }
        // Check the manual M4 journal before starting any cloud transaction.
        switch try library.archive.ackTrialDisposition() {
        case .none, .confirmed: break
        case .pending, .abandoned: return outcome
        }
        let defaults = UserDefaults.standard
        let days = defaults.object(forKey: Self.retentionKey) as? Int ?? Self.defaultRetentionDays
        let entries = library.storageEntries
        outcome.total = entries.count
        onProgress?(outcome)
        let cursorKey = "keeper.offload.cursor." + library.root.path
        let cursor = defaults.string(forKey: cursorKey) ?? ""
        let split = entries.firstIndex { $0.rawPath > cursor } ?? entries.endIndex
        // Resume after the last attempted page. A slow upload never starves a later ready document.
        for slice in [entries[split...], entries[..<split]] {
            for entry in slice {
                guard Date() < deadline, shouldContinue() else { return outcome }
                try Task.checkCancellation()
                defer { defaults.set(entry.rawPath, forKey: cursorKey) }
                // A page whose local copy moved, or may have, changes what an archive scan reads.
                do {
                    let result = try library.archive.offload(entry, olderThan: days, minimumRetentionDays: 1) {
                        try Date() < deadline && shouldContinue() && journalAllowsRemoval(entry) && deletion.permitsRemoval()
                    }
                    outcome.checked += 1
                    switch result {
                    case .offloaded:
                        outcome.offloaded += 1
                        KeeperArchive.archiveChanged()
                    case .awaitingUpload:
                        outcome.awaitingUpload += 1
                        KeeperArchive.archiveChanged()
                    case .kept:
                        break
                    }
                    if outcome.checked & 63 == 0 || result != .kept {
                        onProgress?(outcome)
                    }
                } catch ArchiveOffloadError.downloading {
                    outcome.checked += 1
                    continue
                } catch {
                    KeeperArchive.archiveChanged()
                    throw error
                }
            }
        }
        onProgress?(outcome)
        return outcome
    }

    var isCloudAvailable: Bool {
        store?.available == true
    }

    var cloudFolderName: String? {
        #if os(iOS)
        return (store as? ICloudRecordingStore)?.displayFolderName
        #else
        return nil
        #endif
    }

    var isUserPickedFolder: Bool {
        #if os(iOS)
        return (store as? ICloudRecordingStore)?.isUserPickedFolder == true
        #else
        return false
        #endif
    }

    func usage() throws -> KeeperStorageUsage {
        var usage = KeeperStorageUsage(available: isCloudAvailable,
                                       cloudFolderName: cloudFolderName,
                                       isUserPickedFolder: isUserPickedFolder)
        var entries: [LedgerEntry] = []
        try library.archive.forEachEntry { entries.append($0) }
        let hasOffloadDir = FileManager.default.fileExists(atPath: library.root.path + "/offload-index/raw")
        let rawSizes = try library.localRawFileSizes()
        for entry in entries {
            if hasOffloadDir, let receipt = try library.archive.uploadedCopy(entry) {
                usage.cloudBytes += receipt.byteCount
                #if os(iOS)
                if let drive = store as? ICloudRecordingStore {
                    if usage.available, let cached = try? drive.cachedBytes(for: entry) { usage.phoneBytes += cached }
                    else { usage.phoneBytesIncomplete = true }
                }
                #endif
            }
            if let size = rawSizes[entry.rawPath] {
                usage.phoneBytes += size
            } else if try !hasOffloadDir || library.archive.offloadedPage(entry) == nil {
                throw CoreError.storageFailure
            }
        }
        return usage
    }

    func cloudEntriesForExport() throws -> [LedgerEntry] {
        var entries: [LedgerEntry] = []
        try library.archive.forEachEntry { entry in
            if try library.archive.offloadedPage(entry) != nil { entries.append(entry) }
        }
        return entries
    }

    func prepareExportPage(_ entry: LedgerEntry) throws -> Bool {
        do { _ = try library.archive.verifiedPrimary(entry); return true }
        catch ArchiveOffloadError.downloading { return false }
    }

    #if os(iOS) || os(macOS)
    private func isExportDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func exports(in documents: URL) throws -> [URL] {
        let folder = documents.appending(path: "Exports")
        do {
            guard try isExportDirectory(folder) else { throw CoreError.unsafePath }
            let children = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            return children.filter {
                $0.lastPathComponent.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}(-[0-9]+)?$"#,
                                            options: .regularExpression) != nil
            }.map { folder.appending(path: $0.lastPathComponent) }.sorted { $0.path > $1.path }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    // Called only for a specifically selected export, after destructive confirmation.
    func deleteConfirmedExport(_ folder: URL, documents: URL) throws {
        guard let listed = try exports(in: documents).first(where: { $0.lastPathComponent == folder.lastPathComponent }),
              canonicalPath(listed.deletingLastPathComponent()) == canonicalPath(folder.deletingLastPathComponent()),
              try isExportDirectory(listed) else {
            throw CoreError.unsafePath
        }
        let selectedPath = canonicalPath(listed)
        var failure: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: listed, options: .forDeleting, error: &failure) { url in
            result = Result {
                guard canonicalPath(url) == selectedPath, try isExportDirectory(url),
                      try isExportDirectory(listed.deletingLastPathComponent()) else { throw CoreError.unsafePath }
                var actual: Set<String> = []
                var walkError: Error?
                guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, errorHandler: { _, error in
                    walkError = error
                    return false
                }) else { throw CoreError.storageFailure }
                for case let item as URL in walk {
                    let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isSymbolicLink == false else { throw CoreError.unsafePath }
                    if values.isDirectory == true { continue }
                    guard values.isRegularFile == true else { throw CoreError.unsafePath }
                    actual.insert(item.pathComponents.suffix(walk.level).joined(separator: "/"))
                }
                if let walkError { throw walkError }
                guard actual.contains("export-manifest.json") else { throw CoreError.unsafePath }
                let manifest = try JSONDecoder().decode(KeeperArchive.Manifest.self, from: Data(contentsOf: url.appending(path: "export-manifest.json")))
                let expected = Set(manifest.files.map(\.path))
                guard actual == expected.union(["export-manifest.json"]), actual.contains("ledger/ledger.jsonl"),
                      actual.contains("raw-manifest.json") else { throw CoreError.unsafePath }
                var originals: [String: LedgerEntry] = [:]
                try library.archive.forEachEntry { originals[$0.rawPath] = $0 }
                for item in manifest.files {
                    let bytes = try Data(contentsOf: url.appending(path: item.path))
                    guard archiveSHA256(bytes) == item.sha256 else { throw CoreError.conflict }
                    if let entry = originals[item.path] {
                        guard entry.sha256 == item.sha256, try library.archive.verifiedPrimary(entry) == bytes else { throw CoreError.conflict }
                    } else {
                        // Leave exports containing recovery evidence, user additions or unknown formats intact.
                        guard ["raw-manifest.json", "ledger/ledger.jsonl", "sync-journal.json"].contains(item.path)
                                || (item.path.hasPrefix("windows/") && (item.path.hasSuffix(".json") || item.path.hasSuffix(".jsonl"))) else { throw CoreError.unsafePath }
                    }
                }
                try FileManager.default.removeItem(at: url)
            }
        }
        if let failure { throw failure }
        guard let result else { throw CoreError.storageFailure }
        try result.get()
    }
    #endif
}
