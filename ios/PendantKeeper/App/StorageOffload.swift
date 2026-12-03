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
}

/// Call on the same serial queue as export and journal writes. The supplied journal
/// check uses the deletion lane's current state; an indeterminate state must throw.
struct KeeperStorageOffload: Sendable {
    static let retentionKey = "keeper.storage.retentionDays"
    private let library: KeeperArchive
    private let store: (any ArchiveCloudStore)?
    private let journalAllowsRemoval: @Sendable (LedgerEntry) throws -> Bool
    private let requirePendantRelease: Bool

    /// With `requirePendantRelease`, a raw page is offloaded only after Keeper freed it from its Pendant,
    /// or after the owner forgot that Pendant.
    init(library: KeeperArchive, store: (any ArchiveCloudStore)?, requirePendantRelease: Bool = false,
         journalAllowsRemoval: @escaping @Sendable (LedgerEntry) throws -> Bool) {
        self.library = library
        self.store = store
        self.requirePendantRelease = requirePendantRelease
        self.journalAllowsRemoval = journalAllowsRemoval
        library.archive.setOffloadStore(store)
    }

    init(library: KeeperArchive) {
        #if os(iOS)
        let drive: (any ArchiveCloudStore)? = ICloudRecordingStore()
        #else
        let drive: (any ArchiveCloudStore)? = nil
        #endif
        // The next sync replays every page still on the Pendant and restores its phone copy, which
        // restarts its verified age and keeps it out of any ACK. Offload only pages Keeper itself freed
        // from the Pendant, or pages of a Pendant the owner forgot.
        self.init(library: library, store: drive, requirePendantRelease: true) { _ in
            switch try library.archive.ackTrialDisposition() {
            case .none, .confirmed: return true
            case .pending, .abandoned: return false
            }
        }
    }

    private enum Release { case freed, forgotten, kept(String?) }

    /// Moves old raw pages to iCloud Drive (age limit, Drive re-hash, upload confirmation and durable
    /// receipt are Archive.offload's). With `requirePendantRelease`, a page may leave the phone only when
    /// - R1: Keeper itself confirmed its Pendant freed it (a confirmed storage-free outcome covers its exact
    ///   scope and index) and no storage-freeing hold applies to its recorder, or
    /// - R2: the owner forgot its recorder. Forgetting also settles that recorder's holds.
    /// A pending storage-free request holds every page. `unsaved` lists recorders whose storage-freeing
    /// evidence only memory holds after a failed journal save: their pages stay.
    /// Returns an owner-facing notice when old recordings stay on this iPhone, and why.
    @discardableResult
    func runMaintenance(deadline: Date, shouldContinue: () -> Bool = { !Task.isCancelled },
                        unsaved: Set<String> = []) throws -> String? {
        try library.checkReady()
        let support = library.root.deletingLastPathComponent()
        let disk = try FileManager.default.attributesOfFileSystem(forPath: support.path)
        guard let free = disk[.systemFreeSize] as? NSNumber else { throw CoreError.storageFailure }
        try KeeperCacheCleanup(support: support).trim(freeBytes: free.intValue, deadline: deadline, shouldContinue: shouldContinue)
        guard Date() < deadline, shouldContinue(), store?.available == true else { return nil }
        let deletion = try StorageFreeingJournalSnapshot(root: library.root)
        guard try deletion.permitsRemoval() else { return deletion.pendingNotice }
        // Check the manual M4 journal before starting any cloud transaction.
        switch try library.archive.ackTrialDisposition() {
        case .none, .confirmed: break
        case .pending, .abandoned: return "iCloud offload is held by the manual storage trial journal."
        }
        let defaults = UserDefaults.standard
        let days = defaults.object(forKey: Self.retentionKey) as? Int ?? 30
        let entries = library.storageEntries
        let forgotten = try library.archive.forgottenRecorders()
        let cutoffDay = Self.cutoffDay(days: days, now: Date())
        func release(_ entry: LedgerEntry) throws -> Release {
            let device = entry.scope.device
            if forgotten.contains(device) { return .forgotten }
            if unsaved.contains(device) {
                return .kept("Keeper couldn't save its storage-freeing records for Pendant \(device.prefix(8)), so its "
                    + "recordings stay on this iPhone until a later save succeeds.")
            }
            if let reason = deletion.holdReason(device: device, epoch: KeeperArchive.epoch) { return .kept(reason) }
            guard requirePendantRelease else { return .freed }
            // A repair-route page is the same physical page of the same recorder as its live scope.
            let scope = entry.scope.epoch == KeeperArchive.repairEpoch
                ? try PageScope(device: device, session: entry.scope.session, epoch: KeeperArchive.epoch)
                : entry.scope
            return deletion.confirmedFreed(scope: scope, index: entry.index) ? .freed : .kept(nil)
        }
        var reasons: [String] = []
        var notFreed = 0
        var evidence = false
        let cursorKey = "keeper.offload.cursor." + library.root.path
        let cursor = defaults.string(forKey: cursorKey) ?? ""
        let split = entries.firstIndex { $0.rawPath > cursor } ?? entries.endIndex
        // Resume after the last attempted page. A slow upload never starves a later ready document.
        pages: for slice in [entries[split...], entries[..<split]] {
            for entry in slice {
                guard Date() < deadline, shouldContinue() else { break pages }
                try Task.checkCancellation()
                defer { defaults.set(entry.rawPath, forKey: cursorKey) }
                let decision = try release(entry)
                let old = Self.dayFolder(entry.rawPath).map { $0 < cutoffDay } ?? false
                if case let .kept(reason) = decision {
                    guard old, FileManager.default.fileExists(atPath: library.root.appending(path: entry.rawPath).path) else { continue }
                    if let reason { if !reasons.contains(reason) { reasons.append(reason) } } else { notFreed += 1 }
                    continue
                }
                var viaForgotten = false
                if case .forgotten = decision { viaForgotten = true }
                let disposition: OffloadDisposition
                do {
                    disposition = try library.archive.offload(entry, olderThan: days) {
                        // An R2 release ends the moment the recorder is tracked again.
                        try Date() < deadline && shouldContinue() && journalAllowsRemoval(entry) && deletion.permitsRemoval()
                            && (!viaForgotten || library.archive.isRecorderForgotten(entry.scope.device))
                    }
                } catch ArchiveOffloadError.downloading { continue }
                if disposition == .kept, old, !evidence,
                   FileManager.default.fileExists(atPath: library.root.appending(path: entry.rawPath).path) {
                    evidence = try library.archive.evidenceKeepsOnPhone(entry)
                }
            }
        }
        if evidence {
            reasons.append("Some recordings stay on this iPhone because Keeper keeps review evidence for the same pages, "
                + "for example the empty copy a repaired page replaced. See Needs review.")
        }
        if notFreed > 0 {
            let age = min(365, max(7, days))
            reasons.append(notFreed == 1
                ? "1 old page stays on this iPhone until Keeper frees it from its Pendant with automatic storage freeing, "
                    + "or until you forget that Pendant. It is older than \(age) days."
                : "\(notFreed.formatted()) old pages stay on this iPhone until Keeper frees them from their Pendant with "
                    + "automatic storage freeing, or until you forget that Pendant. They are older than \(age) days.")
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: "\n")
    }

    /// The day folder name of the age cutoff Archive.offload applies.
    static func cutoffDay(days: Int, now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let start = calendar.startOfDay(for: now)
        return formatter.string(from: calendar.date(byAdding: .day, value: -min(365, max(7, days)), to: start) ?? start)
    }

    /// The day folder of a ledger raw path, `raw/<yyyy-MM-dd>/<scope>/<index>.page`. Nil if it has another shape.
    static func dayFolder(_ rawPath: String) -> String? {
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "raw", parts[1].count == 10 else { return nil }
        return String(parts[1])
    }

    func usage() throws -> KeeperStorageUsage {
        var usage = KeeperStorageUsage(available: store?.available == true)
        var entries: [LedgerEntry] = []
        try library.archive.forEachEntry { entries.append($0) }
        for entry in entries {
            if let receipt = try library.archive.uploadedCopy(entry) {
                usage.cloudBytes += receipt.byteCount
                #if os(iOS)
                if let drive = store as? ICloudRecordingStore {
                    if usage.available, let cached = try? drive.cachedBytes(for: entry) { usage.phoneBytes += cached }
                    else { usage.phoneBytesIncomplete = true }
                }
                #endif
            }
            if try library.archive.offloadedPage(entry) == nil {
                let size = try library.root.appending(path: entry.rawPath).resourceValues(forKeys: [.fileSizeKey])
                guard let count = size.fileSize else { throw CoreError.storageFailure }
                usage.phoneBytes += count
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
                                || (item.path.hasPrefix("windows/") && item.path.hasSuffix(".json")) else { throw CoreError.unsafePath }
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
