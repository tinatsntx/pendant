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

/// The latest sync window from one recorder, for maintenance to check against the deletion journal.
struct UnobservedSyncWindow: Sendable {
    let recorder: UUID
    let window: SyncWindow
}

/// Which recorders this iPhone still syncs with, from the sync journal. Offload may release a page
/// of any other recorder that has been silent for the offload age: no sync can deliver that page
/// under its scope again, so its phone copy can't be restored and its age can't restart.
struct RecorderActivity: Sendable, Equatable {
    /// The remembered Pendant and the recorder of an unfinished sync. Never inactive.
    var current: Set<UUID> = []
    /// The latest sync-journal date for each recorder: syncs, journal events, and dates kept from trimming.
    var lastSeen: [UUID: Date] = [:]

    init(current: Set<UUID> = [], lastSeen: [UUID: Date] = [:]) {
        self.current = current
        self.lastSeen = lastSeen
    }

    /// Nil when the journal can't name the recorder of an unfinished sync. Then no recorder counts as inactive.
    init?(journal: SyncJournal) {
        if let active = journal.active {
            guard let recorder = active.peripheral else { return nil }
            current.insert(recorder)
            note(recorder, active.started)
        }
        if let pendant = journal.pendant { current.insert(pendant.id) }
        for (recorder, date) in journal.recorderLastSeen ?? [:] { note(recorder, date) }
        for outcome in journal.history { if let recorder = outcome.peripheral { note(recorder, outcome.finished) } }
        for event in journal.events { if let recorder = event.peripheral { note(recorder, event.date) } }
    }

    private mutating func note(_ recorder: UUID, _ date: Date) {
        lastSeen[recorder] = max(lastSeen[recorder] ?? date, date)
    }

    /// Not in use, not seen since `cutoff`, and no archived page dated on or after `cutoffDay`.
    /// A page's recording day precedes the sync that delivered it, so a recent page also proves a recent
    /// sync. That evidence lives in the backed-up archive and survives a restore to another iPhone.
    func inactiveDevices(in entries: [LedgerEntry], cutoff: Date, cutoffDay: String) -> Set<String> {
        var old: Set<String> = []
        var recent: Set<String> = []
        for entry in entries {
            if let day = KeeperStorageOffload.dayFolder(entry.rawPath), day < cutoffDay {
                old.insert(entry.scope.device)
            } else {
                recent.insert(entry.scope.device)
            }
        }
        return old.subtracting(recent).filter { device in
            guard let recorder = UUID(uuidString: device) else { return false }
            return !current.contains(recorder) && (lastSeen[recorder] ?? .distantPast) < cutoff
        }
    }

    /// Recorders in use that have not synced since `cutoff`.
    func silentCurrent(cutoff: Date) -> Set<UUID> {
        current.filter { (lastSeen[$0] ?? .distantPast) < cutoff }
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

    /// With `requirePendantRelease`, a raw page is offloaded only after its Pendant no longer holds it.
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
        // The next sync replays every page still on the Pendant and restores its phone copy,
        // which restarts its verified age. Offload only pages the Pendant has released.
        self.init(library: library, store: drive, requirePendantRelease: true) { _ in
            switch try library.archive.ackTrialDisposition() {
            case .none, .confirmed: return true
            case .pending, .abandoned: return false
            }
        }
    }

    /// Returns an owner-facing notice when the deletion journal holds raw-page offload.
    /// `unobserved` lists each recorder's latest sync window that the storage-freeing coordinator did not
    /// record. A window that contradicts the journal keeps that recorder's pages on the phone.
    /// `activity` names the recorders in use. Without it, no recorder counts as inactive.
    @discardableResult
    func runMaintenance(deadline: Date, shouldContinue: () -> Bool = { !Task.isCancelled },
                        unobserved: [UnobservedSyncWindow] = [], activity: RecorderActivity? = nil) throws -> String? {
        try library.checkReady()
        let support = library.root.deletingLastPathComponent()
        let disk = try FileManager.default.attributesOfFileSystem(forPath: support.path)
        guard let free = disk[.systemFreeSize] as? NSNumber else { throw CoreError.storageFailure }
        try KeeperCacheCleanup(support: support).trim(freeBytes: free.intValue, deadline: deadline, shouldContinue: shouldContinue)
        guard Date() < deadline, shouldContinue(), store?.available == true else { return nil }
        var journal = try StorageFreeingJournalSnapshot(root: library.root)
        for latest in unobserved {
            journal.checkUnobservedWindow(device: latest.recorder.uuidString, epoch: KeeperArchive.epoch,
                                          oldest: latest.window.oldest, newest: latest.window.newest,
                                          session: latest.window.session)
        }
        let deletion = journal
        guard try deletion.permitsRemoval() else { return deletion.holdNotice }
        // Check the manual M4 journal before starting any cloud transaction.
        switch try library.archive.ackTrialDisposition() {
        case .none, .confirmed: break
        case .pending, .abandoned: return "iCloud offload is held by the manual storage trial journal."
        }
        let defaults = UserDefaults.standard
        let days = defaults.object(forKey: Self.retentionKey) as? Int ?? 30
        let entries = library.storageEntries
        let (cutoff, cutoffDay) = Self.cutoff(days: days, now: Date())
        let inactive = activity?.inactiveDevices(in: entries, cutoff: cutoff, cutoffDay: cutoffDay) ?? []
        func released(_ entry: LedgerEntry) throws -> Bool {
            guard requirePendantRelease else { return true }
            // A repair-route page is the same physical page of the same recorder as its live scope.
            let scope = entry.scope.epoch == KeeperArchive.repairEpoch
                ? try PageScope(device: entry.scope.device, session: entry.scope.session, epoch: KeeperArchive.epoch)
                : entry.scope
            return deletion.releasedFromPendant(scope: scope, index: entry.index,
                                                recorderInactive: inactive.contains(entry.scope.device))
        }
        let notice = try deletion.holdNotice ?? silentRecorderNotice(entries, activity: activity, cutoff: cutoff,
                                                                     cutoffDay: cutoffDay, days: days, released: released)
        let cursorKey = "keeper.offload.cursor." + library.root.path
        let cursor = defaults.string(forKey: cursorKey) ?? ""
        let split = entries.firstIndex { $0.rawPath > cursor } ?? entries.endIndex
        // Resume after the last attempted page. A slow upload never starves a later ready document.
        for slice in [entries[split...], entries[..<split]] {
            for entry in slice {
                guard Date() < deadline, shouldContinue() else { return notice }
                try Task.checkCancellation()
                defer { defaults.set(entry.rawPath, forKey: cursorKey) }
                let free = try released(entry)
                do {
                    _ = try library.archive.offload(entry, olderThan: days) {
                        try free && Date() < deadline && shouldContinue() && journalAllowsRemoval(entry) && deletion.permitsRemoval()
                    }
                } catch ArchiveOffloadError.downloading { continue }
            }
        }
        return notice
    }

    /// The age cutoff Archive.offload applies: a start-of-day date and its day folder name.
    static func cutoff(days: Int, now: Date) -> (date: Date, day: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let start = calendar.startOfDay(for: now)
        let date = calendar.date(byAdding: .day, value: -min(365, max(7, days)), to: start) ?? start
        return (date, formatter.string(from: date))
    }

    /// The day folder of a ledger raw path, `raw/<yyyy-MM-dd>/<scope>/<index>.page`. Nil if it has another shape.
    static func dayFolder(_ rawPath: String) -> String? {
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "raw", parts[1].count == 10 else { return nil }
        return String(parts[1])
    }

    /// The Pendant in use has not synced for the offload age, and old pages it may still hold stay on the
    /// phone. Without this notice a lost Pendant that is still remembered would hold them silently.
    private func silentRecorderNotice(_ entries: [LedgerEntry], activity: RecorderActivity?, cutoff: Date,
                                      cutoffDay: String, days: Int,
                                      released: (LedgerEntry) throws -> Bool) throws -> String? {
        guard requirePendantRelease, let silent = activity?.silentCurrent(cutoff: cutoff), !silent.isEmpty else { return nil }
        for entry in entries {
            guard let recorder = UUID(uuidString: entry.scope.device), silent.contains(recorder),
                  let day = Self.dayFolder(entry.rawPath), day < cutoffDay, try !released(entry),
                  FileManager.default.fileExists(atPath: library.root.appending(path: entry.rawPath).path) else { continue }
            let age = min(365, max(7, days))
            return "iCloud offload is waiting for your Pendant. It hasn't synced for over \(age) days and may still "
                + "hold recordings older than that, so they stay on this iPhone. Sync it to continue. If it is lost "
                + "or replaced, choose the new Pendant and they move to iCloud Drive."
        }
        return nil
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
