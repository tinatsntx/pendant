import Foundation
import Dispatch
import PendantCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A consumer is told after a sync changes the archive or when it becomes readable again.
/// Consumers use the existing open archive for reads. Only the sync engine writes.
@MainActor
public protocol ArchiveConsumer: AnyObject {
    func archiveDidChange(archive: KeeperArchive)
}

struct ArchiveSummary: Equatable {
    struct Day: Equatable, Identifiable {
        let day: String
        let pages: Int
        var id: String { day }
    }
    /// Every saved page file, which syncing, freeing, export and maintenance work with.
    var pages = 0
    /// What the owner sees: a page saved under two Bluetooth IDs counts once.
    var shown = Counts()
    struct Counts: Equatable {
        var pages = 0
        var days: [Day] = []
        var sessions = 0
    }
    var unverifiedFiles = 0
    var conflictFiles = 0
    var quarantinedFiles = 0
    var recoveredPendingFiles = 0
    var hasOnlyReceipts = false
    var state = "Checking the recording archive…"
    var hasNonPendingEvidence: Bool { unverifiedFiles + conflictFiles + quarantinedFiles > 0 }
    var hasEvidence: Bool { hasNonPendingEvidence || recoveredPendingFiles > 0 }
    var canExport: Bool { pages > 0 || hasEvidence || hasOnlyReceipts }
}

enum IngestResult: Equatable {
    case stored(UInt32, audioSeconds: TimeInterval), replay(UInt32), restored(UInt32), conflict(UInt32), unverified(UInt32?)

    var index: UInt32? {
        switch self {
        case .stored(let i, _), .replay(let i), .restored(let i), .conflict(let i): i
        case .unverified(let i): i
        }
    }

    var changesArchive: Bool {
        if case .replay = self { return false }
        return true
    }
}

enum KeeperArchiveError: LocalizedError, Equatable {
    case unavailable(String), notIndexed, emptyArchive, damagedPage(String), exportCancelled
    case unreadablePrimary(UInt32, String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let state): "The archive is not ready (\(state))."
        case .notIndexed: "Unlock the iPhone so \(KeeperAppName.display) can open its archive."
        case .emptyArchive: "The archive has no pages to export yet."
        case .damagedPage(let path): "An archived page failed its hash check: \(path). Nothing was exported."
        case .exportCancelled: "Export cancelled."
        case let .unreadablePrimary(index, reason): "The primary copy of page \(index) could not be verified (\(reason))."
        }
    }
}

/// The app's single PendantCore archive. Pages are keyed by recorder, session and index.
/// A replay with the same bytes is skipped; a replay with different bytes is preserved in
/// `conflicts/` and never replaces the verified copy.
/// Mutable index state belongs to the engine's serial archive queue. Consumers belong to the main actor.
public final class KeeperArchive: @unchecked Sendable {
    static let epoch = "keeper"
    /// Root of the verified archive: raw pages, ledger, and unverified or conflict evidence.
    public let root: URL
    let archive: Archive
    /// Which copy of a page saved under two Bluetooth IDs the owner sees. Display only: nothing that syncs or frees reads it.
    let samePages: SamePageFilter
    private var known: [Key: LedgerEntry] = [:]
    private var knownByDeviceIndex: [DeviceIndexKey: LedgerEntry] = [:]
    /// Evidence names ("unverified/<name>", "conflicts/<name>") kept before this build recorded provenance.
    private var legacyEvidence: Set<String> = []
    /// Syncs whose provenance mark is known to be on disk.
    private var markedSyncs: Set<UUID> = []
    private struct WitnessStream {
        let sync: UUID
        let file: URL
        let handle: FileHandle
        var written: Set<Key>
        var pendingSync = 0
    }
    private var witnessStream: WitnessStream?
    private static let witnessLogName = "witnesses.jsonl"
    private var backupMigrated = false
    private(set) var indexed = false
    private var cachedSummaryStats: (pages: Int, shown: ArchiveSummary.Counts)?
    private struct SessionKey: Hashable { let device: String; let session: UInt32 }
    private var backupMigrationMarker: URL { root.deletingLastPathComponent().appending(path: ".archive-backup-migrated-v1") }
    @MainActor private var consumers: [Weak] = []
    private let now: @Sendable () -> Date
    let policy: any KeeperFilePolicy

    private struct Key: Hashable, Codable { let device: String; let session: UInt32; let index: UInt32 }
    private struct DeviceIndexKey: Hashable { let device: String; let index: UInt32 }
    /// A page that arrived during one sync and could not be verified then, written at capture time. It names its sync
    /// (the window's id), so a copy in another sync's folder binds nothing.
    private struct Arrival: Codable { let sync: UUID; let device: String; let index: UInt32; let sha256: String }
    /// Written when a sync's window is journaled, before its batch is requested: this build records provenance for
    /// everything that sync delivers, so its window never takes the legacy route.
    private struct SyncMark: Codable { let sync: UUID; let device: String }

    /// Per-sync provenance: `<sync id>/sync.json` and one `<index>-<sha256>.json` per unverified arrival.
    static let provenanceFolder = "window-evidence"
    /// The evidence that existed when this build first indexed the archive. Written once, never rewritten.
    static let legacyEvidenceManifest = "window-evidence/legacy-evidence.json"
    /// Written once the legacy manifest is durable, outside its folder. If the manifest is later lost, evidence it
    /// would have listed is not re-frozen: with this marker and no readable manifest, no evidence is legacy.
    static let legacyMigrationMarker = "legacy-evidence-migrated.json"
    /// Archive.preserveUnverifiedCapture refuses larger captures, so a larger evidence file binds nothing.
    static let evidenceByteLimit = 4 * 1024 * 1024
    private final class Weak { weak var value: (any ArchiveConsumer)?; init(_ v: any ArchiveConsumer) { value = v } }

    private static let samePagesLock = NSLock()
    nonisolated(unsafe) private static var samePagesByFolder: [String: SamePageFilter] = [:]

    /// One per support folder, so the archive, the transcripts and the Private switches agree on the copy shown. The
    /// choices are kept in Assistant Library, which the iPhone's backup includes, so a restore keeps them too.
    static func samePages(in support: URL) -> SamePageFilter {
        let folder = support.resolvingSymlinksInPath().standardizedFileURL
        return samePagesLock.withLock {
            if let filter = samePagesByFolder[folder.path] { return filter }
            let filter = SamePageFilter(file: folder.appending(path: "Assistant Library/same-pages.json"))
            samePagesByFolder[folder.path] = filter
            return filter
        }
    }

    public static func defaultRoot() throws -> URL {
        try SyncJournalStore.defaultDirectory().appending(path: "Archive", directoryHint: .isDirectory)
    }

    init(root: URL, protectedDataAvailable: Bool, policy: any KeeperFilePolicy, now: @escaping @Sendable () -> Date = Date.init) throws {
        let parent = root.deletingLastPathComponent()
        try SyncJournalStore.prepare(parent, policy: policy)
        self.policy = policy
        self.root = parent.resolvingSymlinksInPath().appending(path: root.lastPathComponent, directoryHint: .isDirectory)
            .standardizedFileURL
        samePages = Self.samePages(in: parent)
        self.now = now
        // Capture files stay writable while locked if they were open (plan: CompleteUnlessOpen).
        var recovered: [Key: LedgerEntry] = [:]
        archive = try Archive(root: self.root, backupRoot: nil, protection: .completeUnlessOpen,
                              protectedDataAvailable: protectedDataAvailable,
                              onRecoveredEntry: { Self.index($0, in: &recovered) })
        #if os(iOS)
        archive.setOffloadStore(ICloudRecordingStore())
        #endif
        if archive.state == .ready { try finishIndex(recovered) }
    }

    deinit {
        if let handle = witnessStream?.handle {
            try? handle.synchronize()
            try? handle.close()
        }
    }

    func finishSyncWitnesses(for sync: UUID? = nil) {
        guard let stream = witnessStream, sync == nil || stream.sync == sync else { return }
        witnessStream = nil
        try? stream.handle.synchronize()
        try? stream.handle.close()
    }

    var state: ArchiveState { archive.state }

    @MainActor public func addConsumer(_ consumer: any ArchiveConsumer) {
        consumers.removeAll { $0.value == nil || $0.value === consumer }
        consumers.append(Weak(consumer))
    }

    private static let generationLock = NSLock()
    nonisolated(unsafe) private static var generation: UInt64 = 0
    nonisolated(unsafe) private static var privacyObserver: (@Sendable () -> Void)?

    /// Moves synchronously at every change to what an archive scan reads: a page stored, restored or
    /// conflicting (on the ingest queue, the moment it commits), the archive opening or reindexing, the
    /// iPhone unlocking, and storage maintenance moving pages. The privacy index compares it, so text
    /// judged before a change is refused at release while a day is marked (`ArchivePageIndex`). Telling
    /// consumers (`notifyConsumers`) does not move it, so a scan started after the changes stays current.
    static var privacyGeneration: UInt64 { generationLock.withLock { generation } }

    /// Called synchronously at every change, right after `privacyGeneration` moves. Keeper advances its
    /// privacy epoch here (`PrivacyEpoch`), which this package does not know of.
    static func observePrivacyChanges(_ observer: (@Sendable () -> Void)?) {
        generationLock.withLock { privacyObserver = observer }
    }

    static func archiveChanged() {
        let observer = generationLock.withLock { () -> (@Sendable () -> Void)? in
            generation &+= 1
            return privacyObserver
        }
        observer?()
    }

    @MainActor func notifyConsumers() {
        consumers.removeAll { $0.value == nil }
        for consumer in consumers { consumer.value?.archiveDidChange(archive: self) }
    }

    func setProtectedDataAvailable(_ available: Bool) throws {
        // Pages become readable or unreadable: an earlier scan may have missed some.
        defer { Self.archiveChanged() }
        try archive.setProtectedDataAvailable(available)
        if available && !indexed { try buildIndex() }
        if available { try ensureBackupPolicyMigrated() }
    }

    private func ensureBackupPolicyMigrated() throws {
        guard indexed, !backupMigrated, let backup = policy as? KeeperArchiveBackupPolicy else { return }
        if FileManager.default.fileExists(atPath: backupMigrationMarker.path) {
            try backup.apply()
        } else {
            try backup.migrateExistingArchive()
            try? Data("1".utf8).write(to: backupMigrationMarker, options: [.atomic])
        }
        backupMigrated = true
    }

    private func buildIndex() throws {
        guard archive.state == .ready else { return }
        var entries: [Key: LedgerEntry] = [:]
        try archive.forEachEntry { Self.index($0, in: &entries) }
        try finishIndex(entries)
    }

    private static func index(_ entry: LedgerEntry, in entries: inout [Key: LedgerEntry]) {
        guard entry.scope.epoch == epoch || entry.scope.epoch == repairEpoch else { return }
        let key = Key(device: entry.scope.device, session: entry.scope.session, index: entry.index)
        if entries[key]?.scope.epoch != repairEpoch { entries[key] = entry }
    }

    private static func indexByDevice(_ entry: LedgerEntry, in byDeviceIndex: inout [DeviceIndexKey: LedgerEntry]) {
        guard entry.classification != .malformed else { return }
        let key = DeviceIndexKey(device: entry.scope.device, index: entry.index)
        if let current = byDeviceIndex[key] {
            if entry.scope.session > current.scope.session ||
                (entry.scope.session == current.scope.session && entry.scope.epoch == repairEpoch && current.scope.epoch != repairEpoch) {
                byDeviceIndex[key] = entry
            }
        } else {
            byDeviceIndex[key] = entry
        }
    }

    private func finishIndex(_ entries: [Key: LedgerEntry]) throws {
        var names: [String] = []
        for folder in ["conflicts", "unverified"] {
            for file in try contents(root.appending(path: folder)) {
                try requireRegular(file)
                try recordEvidence(folder: folder, name: file.lastPathComponent)
                names.append(folder + "/" + file.lastPathComponent)
            }
        }
        legacyEvidence = try loadLegacyEvidence(freezing: names)
        known = entries
        var byDeviceIndex: [DeviceIndexKey: LedgerEntry] = [:]
        byDeviceIndex.reserveCapacity(entries.count)
        for entry in entries.values {
            Self.indexByDevice(entry, in: &byDeviceIndex)
        }
        knownByDeviceIndex = byDeviceIndex
        cachedSummaryStats = nil
        indexed = true
    }

    /// Earlier builds kept evidence with no record of the recorder or sync that delivered it. The first index by this
    /// build freezes the names of that evidence; evidence captured afterwards is never legacy. A manifest that can't
    /// be read names nothing, so no evidence takes the legacy route. It is never rewritten.
    /// Once the manifest is durable, a migration marker is written beside the window-evidence folder. If the manifest
    /// goes missing after that, the migration is not reopened: no evidence is legacy.
    private func loadLegacyEvidence(freezing current: [String]) throws -> Set<String> {
        let file = root.appending(path: Self.legacyEvidenceManifest)
        let marker = root.appending(path: Self.legacyMigrationMarker)
        let present = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }
        let names: Set<String>
        if present(file) {
            if (try? requireRegular(file)) != nil, let bytes = try? Self.boundedContents(of: file, limit: 64 << 20),
               let listed = try? JSONDecoder().decode([String].self, from: bytes) {
                names = Set(listed)
            } else { names = [] }
        } else if present(marker) {
            return []
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try SyncJournalStore.prepare(file.deletingLastPathComponent(), policy: policy)
            try DurableReplacement.write(encoder.encode(current.sorted()), to: file, protection: policy.journalProtection)
            names = Set(current)
        }
        // The marker follows the manifest, so a crash between them leaves a manifest that the next index reads.
        if !present(marker) {
            try DurableReplacement.write(Data("{\"legacyEvidenceManifest\":\"\(Self.legacyEvidenceManifest)\"}".utf8),
                                         to: marker, protection: policy.journalProtection)
        }
        return names
    }

    /// Reads at most `limit` bytes. Nil when the file is larger: the size is checked before reading, and a file that
    /// grows past the limit meanwhile is rejected after at most `limit + 1` bytes.
    static func boundedContents(of file: URL, limit: Int) throws -> Data? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.seekToEnd() <= UInt64(limit) else { return nil }
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        return data.count <= limit ? data : nil
    }

    private static let repairEpoch = "keeper-repaired"

    func retryAfterFreeingSpace() throws {
        Self.archiveChanged()
        defer { Self.archiveChanged() }
        indexed = false
        cachedSummaryStats = nil
        try archive.retryAfterFreeingSpace()
        try buildIndex()
    }

    func retryAfterIOFault() throws {
        Self.archiveChanged()
        defer { Self.archiveChanged() }
        indexed = false
        cachedSummaryStats = nil
        try archive.retryAfterIOFault()
        try buildIndex()
        try ensureBackupPolicyMigrated()
    }

    func checkReady() throws {
        guard state == .ready, indexed else { throw KeeperArchiveError.unavailable(String(describing: state)) }
    }

    func remaining(in saved: OutstandingWindow, checkCancellation: () throws -> Void = {}) throws -> [PageGap] {
        try checkCancellation()
        try checkReady()
        // Witnesses bind a page from an older session to the sync that delivered it, even across a kill.
        finishSyncWitnesses(for: saved.id)
        var covered: [UInt32] = []
        let witnessRoot = witnesses(for: saved.id)
        for witness in try contents(witnessRoot) {
            try checkCancellation()
            try requireRegular(witness)
            let keys: [Key]
            if witness.lastPathComponent == Self.witnessLogName {
                keys = try decodeWitnessLog(Data(contentsOf: witness), expectedDevice: saved.peripheral.uuidString)
            } else {
                let key = try JSONDecoder().decode(Key.self, from: Data(contentsOf: witness))
                guard key.device == saved.peripheral.uuidString,
                      witness.lastPathComponent == "\(key.index)-\(key.session).json" else { throw CoreError.corruptLedger }
                keys = [key]
            }
            for key in keys {
                try checkCancellation()
                guard saved.gaps.contains(where: { ($0.first...$0.last).contains(key.index) }), let entry = known[key] else { continue }
                if try covers(entry, checkCancellation: checkCancellation) { covered.append(key.index) }
            }
        }
        // A verified primary from the window's own session covers its index, as before.
        // Page indices count up across recording sessions on one recorder, so a verified primary from an earlier
        // session can also cover its index in a window whose status named a later session. That is how stale
        // windows from earlier builds, which kept boundary pages only as evidence, clear. A page from a later
        // session than the window's status was recorded after that window and cannot fill its gap.
        // A recorder can reuse an index, and nothing in a saved window says which recording supplied it, so an
        // earlier page at that index proves nothing by itself. Cross-session coverage needs positive binding to
        // this window's own sync, from this recorder:
        // - An arrival witness. During the sync that saved the window, this recorder delivered bytes at that index
        //   that could not be verified then, and they hash to the verified primary's hash. So the primary is the
        //   page the window was missing. Evidence files can't bind: they name neither the recorder nor the sync, and
        //   another recorder's conflicting replay or this recorder's earlier sync could have left the same bytes.
        // - Legacy evidence, only for a window whose sync this build never saw (no provenance kept for it), and only
        //   where nothing else could have supplied the bytes. Every evidence file at that index must predate this
        //   build's provenance, sit in unverified/, be within the archive's size limit and hash to the primary, and no
        //   other recorder may have a verified primary at that index. A conflict file or any newer evidence there
        //   blocks it. That is how the windows earlier builds left for the December 2 boundary pages clear.
        // The earlier page must also still be the sole capture at that index: no primary from another session of this
        // recorder, and no evidence whose envelope names another session or none. Doubt leaves the gap open.
        let device = saved.peripheral.uuidString
        var sessionsAt: [UInt32: Set<UInt32>] = [:]
        var otherRecorders = Set<UInt32>()
        var candidates: [(key: Key, entry: LedgerEntry)] = []
        for (key, entry) in known {
            try checkCancellation()
            guard saved.gaps.contains(where: { ($0.first...$0.last).contains(key.index) }) else { continue }
            guard key.device == device else {
                otherRecorders.insert(key.index)
                continue
            }
            sessionsAt[key.index, default: []].insert(key.session)
            if key.session <= saved.window.session { candidates.append((key, entry)) }
        }
        let crossSession = Set(candidates.filter { $0.key.session != saved.window.session }.map(\.key.index))
        var evidence: [UInt32: [KeptEvidence]] = [:]
        var provenance = (arrivals: [UInt32: Set<String>](), seen: true)
        if !crossSession.isEmpty {
            evidence = try evidenceFiles(at: crossSession, checkCancellation: checkCancellation)
            provenance = try self.provenance(of: saved, checkCancellation: checkCancellation)
        }
        for (key, entry) in candidates {
            try checkCancellation()
            if key.session != saved.window.session {
                let kept = evidence[key.index, default: []]
                guard sessionsAt[key.index] == [key.session], kept.allSatisfy({ $0.session == key.session }) else { continue }
                let witnessed = provenance.arrivals[key.index]?.contains(entry.sha256) == true
                let legacy = !provenance.seen && !otherRecorders.contains(key.index) && !kept.isEmpty && kept.allSatisfy {
                    $0.folder == "unverified" && legacyEvidence.contains("unverified/" + $0.name) && $0.sha256 == entry.sha256
                }
                guard witnessed || legacy else { continue }
            }
            if try covers(entry, checkCancellation: checkCancellation) { covered.append(key.index) }
        }
        let sorted = covered.sorted()
        return saved.window.clip(saved.gaps).flatMap { $0.removing(sorted) }
    }

    private struct KeptEvidence { let folder: String; let name: String; let session: UInt32?; let sha256: String? }

    /// Every evidence file kept under one of `indices`: its folder and name, its envelope session, and the hash of the
    /// bytes it holds now. Session and hash are nil where the file can't be read or is over the archive's size
    /// limit, which is checked before reading. Such a file binds nothing and, with no readable session, still blocks
    /// cross-session coverage.
    private func evidenceFiles(at indices: Set<UInt32>,
                               checkCancellation: () throws -> Void) throws -> [UInt32: [KeptEvidence]] {
        var result: [UInt32: [KeptEvidence]] = [:]
        for folder in ["unverified", "conflicts"] {
            for file in try contents(root.appending(path: folder)) {
                try checkCancellation()
                guard let prefix = file.lastPathComponent.split(separator: "-").first, let index = UInt32(prefix),
                      indices.contains(index) else { continue }
                try requireRegular(file)
                let bytes = (try? Self.boundedContents(of: file, limit: Self.evidenceByteLimit)) ?? nil
                result[index, default: []].append(.init(folder: folder, name: file.lastPathComponent,
                                                        session: bytes.flatMap { try? FlashPage.trialSession(of: $0) },
                                                        sha256: bytes.map(Self.hash)))
            }
        }
        return result
    }

    /// The provenance this build kept for the sync that saved `saved`: the hashes of the pages from its recorder that
    /// arrived unverified at each index, and whether this build saw that sync at all. Any file in its folder counts as
    /// seen. An entry that doesn't parse, names another recorder or doesn't match its name binds nothing.
    private func provenance(of saved: OutstandingWindow, checkCancellation: () throws -> Void)
        throws -> (arrivals: [UInt32: Set<String>], seen: Bool) {
        let files: [URL]
        do { files = try contents(provenance(for: saved.id)) } catch { return ([:], true) }
        var arrivals: [UInt32: Set<String>] = [:]
        for file in files where file.lastPathComponent != "sync.json" {
            try checkCancellation()
            guard (try? requireRegular(file)) != nil, let bytes = (try? Self.boundedContents(of: file, limit: 4_096)) ?? nil,
                  let arrival = try? JSONDecoder().decode(Arrival.self, from: bytes), arrival.sync == saved.id,
                  arrival.device == saved.peripheral.uuidString,
                  file.lastPathComponent == "\(arrival.index)-\(arrival.sha256).json" else { continue }
            arrivals[arrival.index, default: []].insert(arrival.sha256)
        }
        return (arrivals, !files.isEmpty)
    }

    private func provenance(for sync: UUID) -> URL { root.appending(path: Self.provenanceFolder + "/" + sync.uuidString) }

    /// Marks `sync` as one whose deliveries this build records. Its window then never accepts legacy evidence.
    /// The sync engine writes the mark before it journals the window and requests the batch, so a sync that delivers
    /// nothing, or is killed between a capture and a mark, is never mistaken for an earlier build's. It uses only the
    /// archive's immutable root and policy, so the engine may call it outside the archive queue.
    func writeProvenanceMark(of sync: UUID, device: UUID) throws {
        let folder = provenance(for: sync)
        let mark = folder.appending(path: "sync.json")
        guard (try? FileManager.default.attributesOfItem(atPath: mark.path)) == nil else { return }
        try SyncJournalStore.prepare(folder, policy: policy)
        try DurableReplacement.write(JSONEncoder().encode(SyncMark(sync: sync, device: device.uuidString)), to: mark,
                                     protection: policy.journalProtection)
    }

    /// The archive queue's cached form of `writeProvenanceMark`, used again at capture time.
    private func markProvenance(of sync: UUID, device: UUID) throws {
        guard !markedSyncs.contains(sync) else { return }
        try writeProvenanceMark(of: sync, device: device)
        markedSyncs.insert(sync)
    }

    /// Records that `bytes` arrived at `index` during `record`'s sync and could not be verified then. If a later
    /// build verifies the same bytes, this witness binds them to the gap that sync's window kept at `index`.
    func recordUnverifiedArrival(_ bytes: Data, index: UInt32, during record: SyncRecord) throws {
        guard let device = record.peripheral else { throw JournalError.wrongRecorder }
        try markProvenance(of: record.id, device: device)
        let hash = Self.hash(bytes)
        let folder = provenance(for: record.id)
        try DurableReplacement.write(JSONEncoder().encode(Arrival(sync: record.id, device: device.uuidString, index: index,
                                                                  sha256: hash)),
                                     to: folder.appending(path: "\(index)-\(hash).json"), protection: policy.journalProtection)
    }

    /// Whether `entry` is a valid page under the current rules. A primary on the phone is re-read, checked against its
    /// ledger hash and re-validated.
    /// An offloaded primary's receipt records the classification from the build that offloaded it, which may predate
    /// stricter rules, so the receipt covers only when nothing can re-check it and nothing contradicts it:
    /// - A local copy of the exact bytes (evidence named for the primary's hash whose bytes still hash to it) is
    ///   re-validated, and that decides.
    /// - Otherwise the iCloud Drive copy is read. When it is readable and matches the hash it is re-validated, and that
    ///   decides. When it is readable but fails verification (`changedCopy`: its bytes don't hash to the ledger, or the
    ///   document is not the regular, conflict-free, size-bounded file that was uploaded), it never covers: the one
    ///   copy that could re-check the receipt contradicts it.
    /// - Only when the copy is genuinely unavailable (no iCloud store, still downloading, unreadable or missing) does
    ///   the receipt cover, and then not where this build kept unverified evidence at that index. That evidence shows
    ///   a delivery at the index failed the current checks, and the receipt can't show it wasn't this page.
    /// Any other failure is the archive's, not the copy's, and is thrown.
    private func covers(_ entry: LedgerEntry, checkCancellation: () throws -> Void) throws -> Bool {
        guard try archive.offloadedPage(entry) != nil else {
            do { return Self.validPage(try archive.verifiedPrimary(entry)) != nil }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
        }
        let kept = try evidenceFiles(at: [entry.index], checkCancellation: checkCancellation)[entry.index, default: []]
        for copy in kept where copy.sha256 == entry.sha256 {
            guard let bytes = (try? Self.boundedContents(of: root.appending(path: copy.folder + "/" + copy.name),
                                                         limit: Self.evidenceByteLimit)) ?? nil,
                  Self.hash(bytes) == entry.sha256 else { continue }
            return Self.validPage(bytes) != nil
        }
        do { return Self.validPage(try archive.verifiedPrimary(entry)) != nil }
        catch ArchiveOffloadError.changedCopy { return false }
        catch ArchiveOffloadError.unavailable, ArchiveOffloadError.downloading, ArchiveOffloadError.inaccessible {}
        return !kept.contains { $0.folder == "unverified" && !legacyEvidence.contains("unverified/" + $0.name) }
    }

    private func witnesses(for sync: UUID) -> URL { root.appending(path: "windows/" + sync.uuidString) }

    // On the archive queue, retain only bounded packetless observations from this download.
    // Never reconstruct them from disk, a saved outcome, or erased replay headers. Core checks
    // the schema and compares the complete received envelope again at each destructive write.
    private var observedSync: UUID?
    private var observedCopies: [UInt32: Data] = [:]
    private var observedBytes = 0

    func statusCopies(for sync: UUID) -> [UInt32: Data]? {
        observedSync == sync ? observedCopies : nil
    }

    func ingest(_ bytes: Data, during record: SyncRecord, receivedAt: Date? = nil) throws -> IngestResult {
        guard let device = record.peripheral, let window = record.window else { throw JournalError.wrongRecorder }
        if observedSync != record.id {
            observedSync = record.id
            observedCopies.removeAll()
            observedBytes = 0
        }
        let (result, matchedSession) = try ingestWithSession(bytes, device: device, window: window, receivedAt: receivedAt)
        // Provenance for this sync's window (see `remaining(in:)`): the sync is marked at its first capture, and
        // every page that arrives unverified at a unique index inside the window gets an arrival witness.
        try markProvenance(of: record.id, device: device)
        if case let .unverified(index) = result {
            if let index, window.contains(index) { try recordUnverifiedArrival(bytes, index: index, during: record) }
            return result
        }
        guard let index = result.index, window.contains(index) else { return result }
        let session = try matchedSession ?? FlashPage.trialSession(of: bytes)
        if session != window.session {
            // Status names the current session. A notification may deliver an older session.
            // Bind its verified primary to this window so a relaunch can establish coverage.
            let key = Key(device: device.uuidString, session: session, index: index)
            try recordWindowWitness(key, for: record.id)
        }
        return result
    }

    private func recordWindowWitness(_ key: Key, for sync: UUID) throws {
        if witnessStream?.sync != sync {
            finishSyncWitnesses()
            let folder = witnesses(for: sync)
            try SyncJournalStore.prepare(folder, policy: policy)
            let file = folder.appending(path: Self.witnessLogName)
            var existingKeys = Set<Key>()
            var truncateOffset: UInt64?
            if FileManager.default.fileExists(atPath: file.path) {
                try requireRegular(file)
                let existing = try Data(contentsOf: file)
                existingKeys = Set((try? decodeWitnessLog(existing, expectedDevice: nil)) ?? [])
                if !existing.isEmpty, existing.last != 0x0a {
                    truncateOffset = existing.lastIndex(of: 0x0a).map { UInt64($0 + 1) } ?? 0
                }
            } else {
                try Data().write(to: file, options: [.withoutOverwriting, policy.journalProtection])
                try policy.excludeFromBackup(file)
                try DurableReplacement.syncDirectory(folder)
            }
            let handle = try FileHandle(forUpdating: file)
            if let truncateOffset { try handle.truncate(atOffset: truncateOffset) }
            try handle.seekToEnd()
            witnessStream = WitnessStream(sync: sync, file: file, handle: handle, written: existingKeys)
        }
        guard var stream = witnessStream else { return }
        guard stream.written.insert(key).inserted else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(key)
        line.append(0x0a)
        try stream.handle.write(contentsOf: line)
        stream.pendingSync += 1
        if stream.pendingSync >= 512 {
            try stream.handle.synchronize()
            stream.pendingSync = 0
        }
        witnessStream = stream
    }

    private func decodeWitnessLog(_ bytes: Data, expectedDevice: String?) throws -> [Key] {
        var keys: [Key] = []
        let decoder = JSONDecoder()
        var start = bytes.startIndex
        while start < bytes.endIndex {
            guard let newline = bytes[start...].firstIndex(of: 0x0a) else {
                // An unterminated trailing line after an abrupt power loss is ignored safely.
                break
            }
            let slice = bytes[start..<newline]
            start = bytes.index(after: newline)
            if slice.isEmpty { continue }
            let key = try decoder.decode(Key.self, from: Data(slice))
            if let expectedDevice, key.device != expectedDevice { throw CoreError.corruptLedger }
            keys.append(key)
        }
        return keys
    }

    var canCapture: Bool {
        indexed && (archive.state == .ready || archive.state == .paused)
    }

    /// Persists one storage buffer. Throws only when the archive itself cannot store anything. Moves
    /// `privacyGeneration` before returning whenever the archive may have changed, a failure included.
    func ingest(_ bytes: Data, device: UUID) throws -> IngestResult {
        try ingestWithSession(bytes, device: device).result
    }

    private func ingestWithSession(_ bytes: Data, device: UUID, window: SyncWindow? = nil,
                                   receivedAt: Date? = nil) throws -> (result: IngestResult, matchedSession: UInt32?) {
        do {
            let outcome = try ingestPage(bytes, device: device, window: window, receivedAt: receivedAt ?? now())
            if outcome.result.changesArchive { Self.archiveChanged() }
            return outcome
        } catch {
            Self.archiveChanged()
            throw error
        }
    }

    private func archivedEntryForErasedHeader(_ bytes: Data, device: UUID) -> LedgerEntry? {
        guard let header = FlashPage.erasedHeader(storageBuffer: bytes) else { return nil }
        let deviceID = device.uuidString
        let candidate: LedgerEntry?
        if let session = header.session, session > 0,
           let exact = known[Key(device: deviceID, session: session, index: header.index)],
           exact.classification != .malformed {
            candidate = exact
        } else if let byIndex = knownByDeviceIndex[DeviceIndexKey(device: deviceID, index: header.index)],
                  byIndex.classification != .malformed,
                  header.session == nil || header.session == 0 || byIndex.scope.session <= header.session! {
            candidate = byIndex
        } else {
            candidate = nil
        }
        guard let entry = candidate else { return nil }
        // Confirm the archived copy still exists locally (metadata check works even while locked) or is offloaded.
        if FileManager.default.fileExists(atPath: root.appending(path: entry.rawPath).path) { return entry }
        if (try? archive.offloadedPage(entry)) != nil { return entry }
        return nil
    }

    private func ingestPage(_ bytes: Data, device: UUID, window: SyncWindow?, receivedAt: Date) throws -> (result: IngestResult, matchedSession: UInt32?) {
        guard indexed else { throw KeeperArchiveError.notIndexed }
        guard canCapture else { throw KeeperArchiveError.unavailable(String(describing: archive.state)) }
        guard let page = Self.validPage(bytes), let index = page.index, let session = page.session else {
            if let archived = archivedEntryForErasedHeader(bytes, device: device) {
                return (.replay(archived.index), archived.scope.session)
            }
            // Only a unique index identifies the page for progress, early stopping and the stall timer.
            // An envelope naming several candidates still files its evidence under the first one.
            let unique = try? FlashPage.trialIndex(of: bytes)
            try preserve(bytes, index: unique ?? FlashPage.trialIndexCandidates(of: bytes).first ?? 0, conflict: false)
            return (.unverified(unique), nil)
        }
        if let window, window.contains(index), page.frames.isEmpty, page.classification == .unverified,
           observedCopies[index] == nil, bytes.count <= 8 * 1024 * 1024 - observedBytes {
            observedCopies[index] = bytes
            observedBytes += bytes.count
        }
        let key = Key(device: device.uuidString, session: session, index: index)
        let hash = Self.hash(bytes)
        var epoch = Self.epoch
        if let existing = known[key] {
            if existing.sha256 == hash {
                let present = FileManager.default.fileExists(atPath: root.appending(path: existing.rawPath).path)
                // Before and after a restore, as `retryAfterFreeingSpace` does: a scan running while
                // the page lands is never taken as current.
                if !present { Self.archiveChanged() }
                do { try archive.verifyOrRestorePrimary(bytes, for: existing) }
                catch { throw KeeperArchiveError.unreadablePrimary(index, error.localizedDescription) }
                // A restored page is back in what a scan reads: at the restore itself.
                if !present { Self.archiveChanged() }
                return (present ? .replay(index) : .restored(index), session)
            }
            let original: Data
            do { original = try archive.verifiedPrimary(existing) }
            catch {
                let reason = error.localizedDescription
                try preserve(bytes, index: index, conflict: true)
                throw KeeperArchiveError.unreadablePrimary(index, reason)
            }
            if Self.validPage(original) != nil {
                try preserve(bytes, index: index, conflict: true)
                return (.conflict(index), session) // Coverage rests on the reverified primary.
            }
            // Older Keepers could commit an empty flash payload. Keep the old immutable
            // ledger and bytes, and give the first valid copy a distinct route.
            try preserve(original, index: index, conflict: false)
            epoch = Self.repairEpoch
        }
        let scope = try PageScope(device: key.device, session: session, epoch: epoch)
        // Before the commit as well as after it, as `retryAfterFreeingSpace` does: a scan running while
        // the page lands is never taken as current. Only the privacy generation moves.
        Self.archiveChanged()
        let entry: LedgerEntry
        do {
            (_, entry) = try archive.captureEntry(storageBuffer: bytes, scope: scope, index: index,
                                                  day: day(for: page, receivedAt: receivedAt), receivedAt: receivedAt)
        } catch {
            // A capture can fail after its page landed.
            Self.archiveChanged()
            throw error
        }
        // At the commit itself, before anything else can fail or suspend.
        Self.archiveChanged()
        known[key] = entry
        Self.indexByDevice(entry, in: &knownByDeviceIndex)
        cachedSummaryStats = nil
        // Omi fab07e226686d94f8ae506f5f83c64de947f53b6
        // app/ios/Runner/Batch/LimitlessBatchAudioWriter.swift:28,91-95 (50 packets/second).
        let playable = (page.classification == .audio || page.classification == .unverified)
            && !page.frames.isEmpty && page.frames.allSatisfy { packet in
                guard let toc = packet.first else { return false }
                return [0xb8, 0x78, 0xf8].contains(toc)
            }
        return (.stored(index, audioSeconds: playable ? Double(page.frames.count) / 50 : 0), session)
    }

    /// Read only, for a message held before its batch's START is confirmed: the anomaly `ingest` would report for one
    /// storage buffer (a copy that conflicts with the archived page, or a page that does not verify), with nothing
    /// written. Run on the archive queue, as `ingest` is. Unreadable and offloaded copies are handled by `ingest`.
    func examine(_ bytes: Data, device: UUID) -> IngestResult? {
        guard let page = Self.validPage(bytes), let index = page.index, let session = page.session else {
            if archivedEntryForErasedHeader(bytes, device: device) != nil { return nil }
            return .unverified(try? FlashPage.trialIndex(of: bytes))
        }
        guard let existing = known[Key(device: device.uuidString, session: session, index: index)],
              existing.sha256 != Self.hash(bytes),
              let original = try? archive.inspectLocalPrimary(existing), Self.validPage(original) != nil else { return nil }
        return .conflict(index)
    }

    private static func validPage(_ bytes: Data) -> FlashPage? {
        // TrialFiles.fingerprint verifies the flash payload independently of audio decoding.
        let page = FlashPage.trialPage(storageBuffer: bytes)
        guard page.classification != .malformed, page.flashPageBytes != nil,
              page.index != nil, page.session != nil else { return nil }
        return page
    }

    func preserve(_ bytes: Data, index: UInt32, conflict: Bool) throws {
        let name = "\(index)-\(Self.hash(bytes)).page"
        try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: conflict)
        try recordEvidence(folder: conflict ? "conflicts" : "unverified", name: name)
    }

    /// Day folder from the page's own timestamp when plausible, else today's date.
    /// UNVERIFIED: that the Pendant timestamp is Unix milliseconds on every firmware.
    private func day(for page: FlashPage, receivedAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: RecordingTime.trusted(page.timestampMilliseconds, receivedAt: receivedAt) ?? receivedAt)
    }

    static func hash(_ data: Data) -> String {
        archiveSHA256(data)
    }

    func summary() -> ArchiveSummary {
        var result = ArchiveSummary()
        result.state = String(describing: archive.state)
        result.unverifiedFiles = Self.pageCount(in: root.appending(path: "unverified"))
        result.conflictFiles = Self.pageCount(in: root.appending(path: "conflicts"))
        result.quarantinedFiles = Self.pageCount(in: root.appending(path: "quarantine"))
        result.recoveredPendingFiles = (try? contents(root.appending(path: "recovery/pending")).count) ?? 0
        guard archive.state == .ready else { return result }
        if let cached = cachedSummaryStats {
            result.pages = cached.pages
            result.shown = cached.shown
        } else {
            var days: [String: Int] = [:]
            var sessions = Set<SessionKey>()
            func show(_ entry: LedgerEntry) {
                result.shown.pages += 1
                if let day = Self.dayFolder(in: entry.rawPath) {
                    days[day, default: 0] += 1
                }
                sessions.insert(SessionKey(device: entry.scope.device, session: entry.scope.session))
            }
            // Recovery and ingestion already maintain this index on the archive work queue.
            for entry in known.values where entry.classification != .malformed {
                result.pages += 1
                show(entry)
            }
            if Set(sessions.map(\.device)).count > 1 {
                let entries = known.values.filter { $0.classification != .malformed }
                // If the earlier choices can't be read now, every file counts until the next summary.
                if let hidden = try? samePages.find(in: entries, root: root).hidden, !hidden.isEmpty {
                    result.shown = ArchiveSummary.Counts()
                    days = [:]
                    sessions = []
                    for (offset, entry) in entries.enumerated() where !hidden.contains(offset) { show(entry) }
                }
            }
            result.shown.days = days.keys.sorted().map { ArchiveSummary.Day(day: $0, pages: days[$0] ?? 0) }
            result.shown.sessions = sessions.count
            cachedSummaryStats = (pages: result.pages, shown: result.shown)
        }
        if result.pages == 0 && !result.hasEvidence {
            result.hasOnlyReceipts = ["unverified", "conflicts"].contains { folder in
                (try? contents(root.appending(path: "evidence-inventory/" + folder)).isEmpty) == false
            }
        }
        return result
    }

    struct ReviewEvidenceGroup: Equatable, Sendable, Identifiable {
        let reason: String
        let count: Int
        let sampleIndices: [UInt32]
        var id: String { reason }
    }

    struct ReviewEvidenceSummary: Equatable, Sendable {
        let unverifiedCount: Int
        let conflictCount: Int
        let quarantineCount: Int
        let pendingCount: Int
        let sampledUnverified: Int
        let groups: [ReviewEvidenceGroup]
        var totalClearable: Int { unverifiedCount + conflictCount + quarantineCount }
    }

    /// Privacy-safe structural inspection of `unverified/` pages (and counts of other review folders).
    /// Reports only failure category, protobuf field numbers/wire types, and sample page indices.
    func reviewEvidenceSummary(limit: Int = 250) -> ReviewEvidenceSummary {
        let unverifiedURL = root.appending(path: "unverified")
        let unverifiedFiles = ((try? FileManager.default.contentsOfDirectory(atPath: unverifiedURL.path)) ?? [])
            .filter { $0.hasSuffix(".page") }
            .sorted()
        let conflictCount = Self.pageCount(in: root.appending(path: "conflicts"))
        let quarantineCount = Self.pageCount(in: root.appending(path: "quarantine"))
        let pendingCount = (try? contents(root.appending(path: "recovery/pending")).count) ?? 0

        var counts: [String: Int] = [:]
        var samples: [String: [UInt32]] = [:]
        let inspected = unverifiedFiles.prefix(max(1, limit))
        for name in inspected {
            let fileURL = unverifiedURL.appending(path: name)
            let reason: String
            if let bytes = try? Self.boundedContents(of: fileURL, limit: Self.evidenceByteLimit) {
                reason = FlashPage.diagnoseFailure(storageBuffer: bytes)
            } else {
                reason = "unreadableOrOversized"
            }
            counts[reason, default: 0] += 1
            if let prefix = name.split(separator: "-").first, let index = UInt32(prefix) {
                var list = samples[reason, default: []]
                if list.count < 5, !list.contains(index) {
                    list.append(index)
                    samples[reason] = list
                }
            }
        }
        let groups = counts.map { reason, count in
            ReviewEvidenceGroup(reason: reason, count: count, sampleIndices: samples[reason] ?? [])
        }.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.reason < rhs.reason
        }
        return ReviewEvidenceSummary(
            unverifiedCount: unverifiedFiles.count,
            conflictCount: conflictCount,
            quarantineCount: quarantineCount,
            pendingCount: pendingCount,
            sampledUnverified: inspected.count,
            groups: groups
        )
    }

    /// Removes owner-reviewed evidence files from `unverified/`, `conflicts/`, `quarantine/`, and their
    /// `evidence-inventory/` receipts so storage freeing and cloud offload are no longer blocked.
    /// Verified archived pages under `raw/` and `ledger/` are never touched.
    @discardableResult
    func clearReviewEvidence() throws -> Int {
        guard archive.state == .ready else { throw KeeperArchiveError.unavailable(String(describing: archive.state)) }
        let files = FileManager.default
        var removed = 0
        for folder in ["unverified", "conflicts", "quarantine"] {
            let dir = root.appending(path: folder)
            for item in try contents(dir) {
                try files.removeItem(at: item)
                removed += 1
            }
            if files.fileExists(atPath: dir.path) { try? DurableReplacement.syncDirectory(dir) }
            let inv = root.appending(path: "evidence-inventory/" + folder)
            for receipt in try contents(inv) {
                try files.removeItem(at: receipt)
            }
            if files.fileExists(atPath: inv.path) { try? DurableReplacement.syncDirectory(inv) }
        }
        legacyEvidence.removeAll()
        Self.archiveChanged()
        return removed
    }

    private static func dayFolder(in rawPath: String) -> String? {
        guard rawPath.hasPrefix("raw/") else { return nil }
        let rest = rawPath.dropFirst(4)
        guard let slash1 = rest.firstIndex(of: "/") else { return nil }
        let afterDay = rest[rest.index(after: slash1)...]
        guard let slash2 = afterDay.firstIndex(of: "/") else { return nil }
        let afterScope = afterDay[afterDay.index(after: slash2)...]
        guard !afterScope.isEmpty, afterScope.firstIndex(of: "/") == nil else { return nil }
        return String(rest[..<slash1])
    }

    private static func pageCount(in folder: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".page") }.count
    }

    // Only ENOENT denotes an absent optional folder. A file, broken link or unreadable
    // directory at the same path must fail the export.
    private func contents(_ folder: URL) throws -> [URL] {
        let files = FileManager.default
        do {
            let attributes = try files.attributesOfItem(atPath: folder.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw KeeperArchiveError.damagedPage(folder.path)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    private func requireRegular(_ file: URL) throws {
        let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
        guard type == .typeRegular, file.standardizedFileURL.path == file.resolvingSymlinksInPath().path else {
            throw KeeperArchiveError.damagedPage(file.path)
        }
    }

    private func recordEvidence(folder: String, name: String) throws {
        let directory = root.appending(path: "evidence-inventory/" + folder)
        let receipt = directory.appending(path: name)
        // Legacy name-only receipts were written before the capture. Upgrade them
        // only after preserve or buildIndex has seen the corresponding file.
        let bytes = Data("saved\n\(name)".utf8)
        if FileManager.default.fileExists(atPath: receipt.path) {
            try requireRegular(receipt)
            let existing = try Data(contentsOf: receipt)
            if existing == bytes { return }
            guard existing == Data(name.utf8) else { throw KeeperArchiveError.damagedPage(receipt.path) }
        }
        try SyncJournalStore.prepare(directory, policy: policy)
        try DurableReplacement.write(bytes, to: receipt, protection: policy.journalProtection)
    }

    #if canImport(Darwin)
    private typealias DirStream = UnsafeMutablePointer<DIR>
    #else
    private typealias DirStream = OpaquePointer
    #endif

    private static func direntNamePointer(_ entry: UnsafeMutablePointer<dirent>) -> UnsafePointer<CChar> {
        UnsafeRawPointer(entry)
            .advanced(by: MemoryLayout<dirent>.offset(of: \.d_name)!)
            .assumingMemoryBound(to: CChar.self)
    }

    private static func isDotOrDotDot(_ name: UnsafePointer<CChar>) -> Bool {
        if name[0] == 0x2e {
            if name[1] == 0 { return true }
            if name[1] == 0x2e && name[2] == 0 { return true }
        }
        return false
    }

    /// Fast POSIX scan of `raw/<day>/<scope>/<index>.page` returning each regular file's byte size keyed by
    /// `raw/<day>/<scope>/<file>`. Opens each directory once and uses `fstatat(..., AT_SYMLINK_NOFOLLOW)`
    /// (keeps Darwin/Glibc confined to this file).
    func localRawFileSizes() throws -> [String: Int] {
        let rawURL = root.appending(path: "raw")
        let rawFD = open(rawURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if rawFD < 0 {
            let err = errno
            if err == ENOENT { return [:] }
            if err == ENOTDIR || err == ELOOP { throw KeeperArchiveError.damagedPage(rawURL.path) }
            throw Self.posixError(err)
        }
        guard let rawDir = fdopendir(rawFD) else {
            let err = errno
            _ = close(rawFD)
            throw Self.posixError(err)
        }
        defer { closedir(rawDir) }

        var sizes: [String: Int] = [:]
        sizes.reserveCapacity(known.count)
        let rawBase = rawURL.path
        while true {
            errno = 0
            guard let dayEntry = readdir(rawDir) else {
                if errno != 0 { throw Self.posixError() }
                break
            }
            let dayPtr = Self.direntNamePointer(dayEntry)
            if dayPtr[0] == 0x2e { continue }
            let dayName = String(cString: dayPtr)
            let dayPath = rawBase + "/" + dayName
            let dayDir = try Self.openDirStream(at: dayPath)
            defer { closedir(dayDir) }

            while true {
                errno = 0
                guard let scopeEntry = readdir(dayDir) else {
                    if errno != 0 { throw Self.posixError() }
                    break
                }
                let scopePtr = Self.direntNamePointer(scopeEntry)
                if scopePtr[0] == 0x2e { continue }
                let scopeName = String(cString: scopePtr)
                let scopePath = dayPath + "/" + scopeName
                let scopeDir = try Self.openDirStream(at: scopePath)
                defer { closedir(scopeDir) }
                let scopeFD = dirfd(scopeDir)
                let prefix = "raw/\(dayName)/\(scopeName)/"

                while true {
                    errno = 0
                    guard let fileEntry = readdir(scopeDir) else {
                        if errno != 0 { throw Self.posixError() }
                        break
                    }
                    let filePtr = Self.direntNamePointer(fileEntry)
                    if Self.isDotOrDotDot(filePtr) { continue }
                    var st = stat()
                    guard fstatat(scopeFD, filePtr, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw Self.posixError()
                    }
                    if (st.st_mode & S_IFMT) == S_IFREG {
                        sizes[prefix + String(cString: filePtr)] = Int(st.st_size)
                    }
                }
            }
        }
        return sizes
    }

    private static func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func openDirStream(at fullPath: String) throws -> DirStream {
        let childFD = open(fullPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard childFD >= 0 else {
            let err = errno
            if err == ENOTDIR || err == ELOOP { throw KeeperArchiveError.damagedPage(fullPath) }
            throw posixError(err)
        }
        guard let stream = fdopendir(childFD) else {
            let err = errno
            _ = close(childFD)
            throw posixError(err)
        }
        return stream
    }

    private func rawFiles(isCancelled: (@Sendable () -> Bool)? = nil) throws -> Set<String> {
        let rawURL = root.appending(path: "raw")
        let rawFD = open(rawURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if rawFD < 0 {
            let err = errno
            if err == ENOENT { return [] }
            if err == ENOTDIR || err == ELOOP { throw KeeperArchiveError.damagedPage(rawURL.path) }
            throw Self.posixError(err)
        }
        guard let rawDir = fdopendir(rawFD) else {
            let err = errno
            _ = close(rawFD)
            throw Self.posixError(err)
        }
        defer { closedir(rawDir) }

        var paths = Set<String>()
        paths.reserveCapacity(known.count)
        let rawBase = rawURL.path
        while true {
            if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
            errno = 0
            guard let dayEntry = readdir(rawDir) else {
                if errno != 0 { throw Self.posixError() }
                break
            }
            let dayPtr = Self.direntNamePointer(dayEntry)
            if Self.isDotOrDotDot(dayPtr) { continue }
            let dayName = String(cString: dayPtr)
            let dayPath = rawBase + "/" + dayName
            let dayDir = try Self.openDirStream(at: dayPath)
            defer { closedir(dayDir) }

            while true {
                if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
                errno = 0
                guard let scopeEntry = readdir(dayDir) else {
                    if errno != 0 { throw Self.posixError() }
                    break
                }
                let scopePtr = Self.direntNamePointer(scopeEntry)
                if Self.isDotOrDotDot(scopePtr) { continue }
                let scopeName = String(cString: scopePtr)
                let scopePath = dayPath + "/" + scopeName
                let scopeDir = try Self.openDirStream(at: scopePath)
                defer { closedir(scopeDir) }
                let scopeFD = dirfd(scopeDir)
                let prefix = "raw/\(dayName)/\(scopeName)/"

                while true {
                    errno = 0
                    guard let fileEntry = readdir(scopeDir) else {
                        if errno != 0 { throw Self.posixError() }
                        break
                    }
                    let filePtr = Self.direntNamePointer(fileEntry)
                    if Self.isDotOrDotDot(filePtr) { continue }
                    var st = stat()
                    guard fstatat(scopeFD, filePtr, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw Self.posixError()
                    }
                    let fileName = String(cString: filePtr)
                    guard (st.st_mode & S_IFMT) == S_IFREG else {
                        throw KeeperArchiveError.damagedPage(scopePath + "/" + fileName)
                    }
                    paths.insert(prefix + fileName)
                }
            }
        }
        return paths
    }

    private func checkForUnrecoveredWrites(isCancelled: (@Sendable () -> Bool)? = nil) throws {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw Self.posixError() }
        guard let rootDir = fdopendir(rootFD) else {
            let err = errno
            _ = close(rootFD)
            throw Self.posixError(err)
        }
        defer { closedir(rootDir) }

        func scan(_ stream: DirStream, path: String, depth: Int) throws {
            if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
            let fd = dirfd(stream)
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw Self.posixError() }
                    break
                }
                let namePtr = Self.direntNamePointer(entry)
                if Self.isDotOrDotDot(namePtr) { continue }
                if depth == 0 && strcmp(namePtr, "recovery") == 0 { continue }
                if strncmp(namePtr, ".pending-", 9) == 0 {
                    throw KeeperArchiveError.damagedPage(path + "/" + String(cString: namePtr))
                }
                let dtype = Int32(entry.pointee.d_type)
                let isDir: Bool
                if dtype == Int32(DT_DIR) {
                    isDir = true
                } else if dtype == Int32(DT_UNKNOWN) {
                    var st = stat()
                    guard fstatat(fd, namePtr, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw Self.posixError()
                    }
                    isDir = (st.st_mode & S_IFMT) == S_IFDIR
                } else {
                    isDir = false
                }
                if isDir {
                    let childPath = path + "/" + String(cString: namePtr)
                    let childFD = open(childPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else {
                        let err = errno
                        if err == ELOOP || err == ENOTDIR { continue }
                        throw Self.posixError(err)
                    }
                    guard let childStream = fdopendir(childFD) else {
                        let err = errno
                        _ = close(childFD)
                        throw Self.posixError(err)
                    }
                    defer { closedir(childStream) }
                    try scan(childStream, path: childPath, depth: depth + 1)
                }
            }
        }
        try scan(rootDir, path: root.path, depth: 0)
    }

    private static func posixWrite(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, buf, count)
        #else
        Glibc.write(fd, buf, count)
        #endif
    }

    private static func copyVerifiedLocalPage(from sourcePath: String, to targetPath: String, expectedSHA256: String,
                                              rawPath: String) throws {
        let srcFD = open(sourcePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            let err = errno
            if err == ELOOP { throw KeeperArchiveError.damagedPage(rawPath) }
            throw posixError(err)
        }
        defer { _ = close(srcFD) }
        var st = stat()
        guard fstat(srcFD, &st) == 0 else { throw posixError() }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else {
            throw KeeperArchiveError.damagedPage(rawPath)
        }
        let size = Int(st.st_size)
        var bytes = Data(count: size)
        var readTotal = 0
        try bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while readTotal < size {
                let n = read(srcFD, base.advanced(by: readTotal), size - readTotal)
                if n > 0 { readTotal += n }
                else if n == 0 { break }
                else if errno == EINTR { continue }
                else { throw posixError() }
            }
        }
        if readTotal != size { bytes.count = readTotal }
        // Confirm no extra bytes were appended past st_size.
        var trailing: UInt8 = 0
        while true {
            let extra = read(srcFD, &trailing, 1)
            if extra == 0 { break }
            if extra > 0 { bytes.append(trailing); continue }
            if errno == EINTR { continue }
            throw posixError()
        }
        guard Self.hash(bytes) == expectedSHA256 else {
            throw KeeperArchiveError.damagedPage(rawPath)
        }
        let dstFD = open(targetPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
        guard dstFD >= 0 else { throw posixError() }
        var writeFailure: Error?
        bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let n = Self.posixWrite(dstFD, base.advanced(by: written), bytes.count - written)
                if n > 0 { written += n }
                else if n < 0 && errno == EINTR { continue }
                else { writeFailure = posixError(); return }
            }
        }
        let closeResult = close(dstFD)
        if let writeFailure { throw writeFailure }
        if closeResult != 0 { throw posixError() }
    }

    private final class ExportProgressState: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = 0
        private var firstError: Error?

        func shouldStop(isCancelled: (@Sendable () -> Bool)?) -> Bool {
            if isCancelled?() == true {
                record(KeeperArchiveError.exportCancelled)
                return true
            }
            return lock.withLock { firstError != nil }
        }

        func record(_ error: Error) {
            lock.withLock { if firstError == nil { firstError = error } }
        }

        func error() -> Error? { lock.withLock { firstError } }

        func increment() -> Int {
            lock.withLock {
                completed += 1
                return completed
            }
        }
    }

    // MARK: Export

    struct ManifestFile: Codable, Equatable { let path: String; let sha256: String }
    struct Manifest: Codable {
        let files: [ManifestFile]
        var evidenceOnly: Bool?
        var inICloudDrive: [ManifestFile]?
    }

    // Access only on the archive queue. This snapshot reuses the Keeper index built at open.
    var storageEntries: [LedgerEntry] { known.values.sorted { $0.rawPath < $1.rawPath } }

    /// Copies verified raw pages, a consolidated ledger, evidence folders and manifests into
    /// Documents/Exports/<timestamp>/. The folder appears only after every page re-verifies.
    /// On a PC: `archive_verify.py scan <export> --out <report>` and
    /// `archive_verify.py check-copy <export>/export-manifest.json <export>`.
    func export(documents: URL, staging: URL, extra: [String: Data] = [:], complete: Bool = false,
                isCancelled: (@Sendable () -> Bool)? = nil,
                onProgress: (@Sendable (_ completed: Int, _ total: Int, _ stage: String) -> Void)? = nil) throws -> URL {
        guard archive.state == .ready else { throw KeeperArchiveError.unavailable(String(describing: archive.state)) }
        let files = FileManager.default
        let work = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: work) }
        onProgress?(0, 0, "Checking archive…")
        var listed: [ManifestFile] = []
        var raw: [ManifestFile] = []
        var inCloud: [ManifestFile] = []
        var ledgerLines = Data()
        let lineEncoder = JSONEncoder()
        lineEncoder.outputFormatting = [.sortedKeys]
        var entries: [LedgerEntry] = []
        try archive.forEachEntry { entries.append($0) }
        if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
        try checkForUnrecoveredWrites(isCancelled: isCancelled)
        let localPaths = try rawFiles(isCancelled: isCancelled)
        guard localPaths.isSubset(of: Set(entries.map(\.rawPath))) else {
            throw KeeperArchiveError.damagedPage("unaccounted raw files")
        }
        entries.sort { ($0.rawPath, $0.index) < ($1.rawPath, $1.index) }

        var localToCopy: [LedgerEntry] = []
        localToCopy.reserveCapacity(entries.count)
        var offloaded: [LedgerEntry] = []
        listed.reserveCapacity(entries.count + 32)
        raw.reserveCapacity(entries.count)
        ledgerLines.reserveCapacity(entries.count * 220)

        var createdDirs = Set<String>()
        for entry in entries {
            guard entry.rawPath.hasPrefix("raw/"), !entry.rawPath.contains("..") else {
                throw KeeperArchiveError.damagedPage(entry.rawPath)
            }
            ledgerLines.append(try lineEncoder.encode(entry))
            ledgerLines.append(0x0a)
            if localPaths.contains(entry.rawPath) {
                localToCopy.append(entry)
                if let slash = entry.rawPath.lastIndex(of: "/") {
                    let dirRel = String(entry.rawPath[..<slash])
                    if createdDirs.insert(dirRel).inserted {
                        try files.createDirectory(atPath: work.path + "/" + dirRel, withIntermediateDirectories: true)
                    }
                }
            } else {
                offloaded.append(entry)
            }
        }

        let totalPages = localToCopy.count + offloaded.count
        onProgress?(0, totalPages, "Copying verified pages…")

        if !localToCopy.isEmpty {
            let rootPath = root.path
            let workPath = work.path
            let progressState = ExportProgressState()
            let entriesSnapshot = localToCopy
            if entriesSnapshot.count >= 256 {
                let workerCount = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
                let batchSize = (entriesSnapshot.count + workerCount - 1) / workerCount
                DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                    let start = worker * batchSize
                    let end = min(entriesSnapshot.count, start + batchSize)
                    guard start < end else { return }
                    for i in start..<end {
                        if (i - start) & 31 == 0, progressState.shouldStop(isCancelled: isCancelled) { return }
                        let entry = entriesSnapshot[i]
                        do {
                            try Self.copyVerifiedLocalPage(
                                from: rootPath + "/" + entry.rawPath,
                                to: workPath + "/" + entry.rawPath,
                                expectedSHA256: entry.sha256,
                                rawPath: entry.rawPath
                            )
                            let done = progressState.increment()
                            if done & 255 == 0 || done == totalPages {
                                onProgress?(done, totalPages, "Copying verified pages…")
                            }
                        } catch {
                            progressState.record(error)
                            return
                        }
                    }
                }
                if let failure = progressState.error() { throw failure }
            } else {
                for (i, entry) in entriesSnapshot.enumerated() {
                    if i & 31 == 0, isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
                    try Self.copyVerifiedLocalPage(
                        from: rootPath + "/" + entry.rawPath,
                        to: workPath + "/" + entry.rawPath,
                        expectedSHA256: entry.sha256,
                        rawPath: entry.rawPath
                    )
                    let done = i + 1
                    if done & 63 == 0 || done == totalPages {
                        onProgress?(done, totalPages, "Copying verified pages…")
                    }
                }
            }
            for entry in entriesSnapshot {
                listed.append(.init(path: entry.rawPath, sha256: entry.sha256))
                raw.append(.init(path: String(entry.rawPath.dropFirst(4)), sha256: entry.sha256))
            }
        }

        var completedCount = localToCopy.count
        for entry in offloaded {
            if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
            guard try archive.offloadedPage(entry) != nil else { throw KeeperArchiveError.damagedPage(entry.rawPath) }
            if !complete {
                inCloud.append(.init(path: entry.rawPath, sha256: entry.sha256))
                completedCount += 1
                continue
            }
            let bytes = try archive.verifiedPrimary(entry)
            guard Self.hash(bytes) == entry.sha256 else { throw KeeperArchiveError.damagedPage(entry.rawPath) }
            let target = work.appending(path: entry.rawPath)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .withoutOverwriting)
            listed.append(.init(path: entry.rawPath, sha256: entry.sha256))
            raw.append(.init(path: String(entry.rawPath.dropFirst(4)), sha256: entry.sha256))
            completedCount += 1
            if completedCount & 63 == 0 || completedCount == totalPages {
                onProgress?(completedCount, totalPages, "Copying verified pages…")
            }
        }
        if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
        onProgress?(totalPages, totalPages, "Checking sync windows & evidence…")
        try write(ledgerLines, "ledger/ledger.jsonl", in: work, listing: &listed)
        for folder in ["recovery/pending", "offload-index/interrupted"] {
            for file in try contents(root.appending(path: folder)) {
                try requireRegular(file)
                try write(Data(contentsOf: file), folder + "/" + file.lastPathComponent, in: work, listing: &listed)
            }
        }
        var unconfirmedReceipts: [String] = []
        for folder in ["unverified", "conflicts", "quarantine"] {
            let source = root.appending(path: folder)
            let evidence = try contents(source)
            let receipts = try contents(root.appending(path: "evidence-inventory/" + folder))
            let names = Set(evidence.map(\.lastPathComponent))
            for receipt in receipts where !names.contains(receipt.lastPathComponent) {
                try requireRegular(receipt)
                let name = receipt.lastPathComponent
                guard try Data(contentsOf: receipt) == Data(name.utf8),
                      name.range(of: #"^[0-9]+-[0-9a-f]{64}\.page$"#, options: .regularExpression) != nil else {
                    throw KeeperArchiveError.damagedPage("missing \(folder) evidence: \(name)")
                }
                unconfirmedReceipts.append("evidence-inventory/\(folder)/\(name)")
            }
            for file in evidence {
                try requireRegular(file)
                let name = file.lastPathComponent
                let bytes = try Data(contentsOf: file)
                let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
                guard file.pathExtension == "page", parts.count == 2, UInt32(parts[0]) != nil,
                      String(parts[1]) == Self.hash(bytes) else { throw KeeperArchiveError.damagedPage(name) }
                try write(bytes, "evidence/\(folder)/\(name)", in: work, listing: &listed)
            }
        }
        if !unconfirmedReceipts.isEmpty {
            try write(JSONEncoder.keeper.encode(unconfirmedReceipts.sorted()), "recovery/unconfirmed-evidence-receipts.json",
                      in: work, listing: &listed)
        }
        guard !entries.isEmpty || listed.contains(where: { $0.path.hasPrefix("evidence/") || $0.path.hasPrefix("recovery/") }) else {
            throw KeeperArchiveError.emptyArchive
        }
        for (name, bytes) in extra.sorted(by: { $0.key < $1.key }) {
            try write(bytes, name, in: work, listing: &listed)
        }
        finishSyncWitnesses()
        for window in try contents(root.appending(path: "windows")) {
            if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
            guard UUID(uuidString: window.lastPathComponent) != nil else { throw KeeperArchiveError.damagedPage(window.path) }
            for (fileIndex, file) in (try contents(window)).enumerated() {
                if fileIndex & 63 == 0, isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
                try requireRegular(file)
                let bytes = try Data(contentsOf: file)
                if file.lastPathComponent == Self.witnessLogName {
                    let keys: [Key]
                    do { keys = try decodeWitnessLog(bytes, expectedDevice: nil) }
                    catch { throw KeeperArchiveError.damagedPage(file.path) }
                    guard keys.allSatisfy({ known[$0] != nil }) else {
                        throw KeeperArchiveError.damagedPage(file.path)
                    }
                } else {
                    let key = try JSONDecoder().decode(Key.self, from: bytes)
                    guard file.lastPathComponent == "\(key.index)-\(key.session).json", known[key] != nil else {
                        throw KeeperArchiveError.damagedPage(file.path)
                    }
                }
                try write(bytes, "windows/\(window.lastPathComponent)/\(file.lastPathComponent)", in: work, listing: &listed)
            }
        }
        if isCancelled?() == true { throw KeeperArchiveError.exportCancelled }
        onProgress?(totalPages, totalPages, "Writing manifests…")
        let encoder = JSONEncoder.keeper
        let remoteRaw = inCloud.map { ManifestFile(path: String($0.path.dropFirst(4)), sha256: $0.sha256) }
        try write(encoder.encode(Manifest(files: raw.sorted { $0.path < $1.path }, inICloudDrive: remoteRaw.isEmpty ? nil : remoteRaw)), "raw-manifest.json",
                  in: work, listing: &listed)
        try encoder.encode(Manifest(files: listed.sorted { $0.path < $1.path }, evidenceOnly: entries.isEmpty,
                                   inICloudDrive: inCloud.isEmpty ? nil : inCloud))
            .write(to: work.appending(path: "export-manifest.json"), options: .withoutOverwriting)

        let exports = documents.appending(path: "Exports", directoryHint: .isDirectory)
        try SyncJournalStore.prepare(exports, policy: policy)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'_'HHmmss"
        var name = formatter.string(from: now())
        var suffix = 2
        while files.fileExists(atPath: exports.appending(path: name).path) {
            name = formatter.string(from: now()) + "-\(suffix)"
            suffix += 1
        }
        let destination = exports.appending(path: name, directoryHint: .isDirectory)
        try policy.excludeFromBackup(work)
        try files.moveItem(at: work, to: destination)
        do { try policy.excludeFromBackup(destination) }
        catch {
            try files.moveItem(at: destination, to: work)
            throw error
        }
        return destination
    }

    private func write(_ bytes: Data, _ path: String, in work: URL, listing: inout [ManifestFile]) throws {
        let target = work.appending(path: path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target, options: .withoutOverwriting)
        listing.append(.init(path: path, sha256: Self.hash(bytes)))
    }
}
