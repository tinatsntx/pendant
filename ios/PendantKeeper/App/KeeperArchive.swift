import CryptoKit
import Foundation
import PendantCore

/// Integration hook for later features (audio, transcripts). A consumer is told after a sync
/// changes the archive. Consumers read `KeeperArchive.root`; only the sync engine writes.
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
    var pages = 0
    var days: [Day] = []
    var sessions = 0
    var unverifiedFiles = 0
    var conflictFiles = 0
    var quarantinedFiles = 0
    var state = "ready"
    var hasEvidence: Bool { unverifiedFiles + conflictFiles + quarantinedFiles > 0 }
}

enum IngestResult: Equatable {
    case stored(UInt32), replay(UInt32), conflict(UInt32), unverified(UInt32?)

    var index: UInt32? {
        switch self {
        case .stored(let i), .replay(let i), .conflict(let i): i
        case .unverified(let i): i
        }
    }

    var changesArchive: Bool {
        if case .replay = self { return false }
        return true
    }
}

enum KeeperArchiveError: LocalizedError, Equatable {
    case unavailable(String), notIndexed, emptyArchive, damagedPage(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let state): "The archive is not ready (\(state))."
        case .notIndexed: "Unlock the iPhone so Pendant Keeper can open its archive."
        case .emptyArchive: "The archive has no pages to export yet."
        case .damagedPage(let path): "An archived page failed its hash check: \(path). Nothing was exported."
        }
    }
}

/// The app's single PendantCore archive. Pages are keyed by recorder, session and index.
/// A replay with the same bytes is skipped; a replay with different bytes is preserved in
/// `conflicts/` and never replaces the verified copy.
@MainActor
public final class KeeperArchive {
    static let epoch = "keeper"
    /// Root of the verified archive: raw pages, ledger, and unverified or conflict evidence.
    public let root: URL
    private(set) var archive: Archive
    private var known: [Key: String] = [:]
    private(set) var indexed = false
    private var consumers: [Weak] = []
    private let now: () -> Date

    private struct Key: Hashable { let device: String; let session: UInt32; let index: UInt32 }
    private final class Weak { weak var value: (any ArchiveConsumer)?; init(_ v: any ArchiveConsumer) { value = v } }

    public static func defaultRoot() throws -> URL {
        try SyncJournalStore.defaultDirectory().appending(path: "Archive", directoryHint: .isDirectory)
    }

    init(root: URL, protectedDataAvailable: Bool, now: @escaping () -> Date = Date.init) throws {
        let parent = root.deletingLastPathComponent()
        try SyncJournalStore.prepare(parent)
        self.root = parent.resolvingSymlinksInPath().appending(path: root.lastPathComponent, directoryHint: .isDirectory)
            .standardizedFileURL
        self.now = now
        // Capture files stay writable while locked if they were open (plan: CompleteUnlessOpen).
        archive = try Archive(root: self.root, backupRoot: nil, protection: .completeUnlessOpen,
                              protectedDataAvailable: protectedDataAvailable)
        if protectedDataAvailable { try buildIndex() }
    }

    var state: ArchiveState { archive.state }

    public func addConsumer(_ consumer: any ArchiveConsumer) {
        consumers.removeAll { $0.value == nil || $0.value === consumer }
        consumers.append(Weak(consumer))
    }

    func notifyConsumers() {
        consumers.removeAll { $0.value == nil }
        for consumer in consumers { consumer.value?.archiveDidChange(archive: self) }
    }

    func setProtectedDataAvailable(_ available: Bool) throws {
        try archive.setProtectedDataAvailable(available)
        if available && !indexed { try buildIndex() }
    }

    private func buildIndex() throws {
        guard archive.state == .ready else { return }
        var map: [Key: String] = [:]
        try archive.forEachEntry { entry in
            guard entry.scope.epoch == Self.epoch else { return }
            map[Key(device: entry.scope.device, session: entry.scope.session, index: entry.index)] = entry.sha256
        }
        known = map
        indexed = true
    }

    var canCapture: Bool {
        indexed && (archive.state == .ready || archive.state == .paused)
    }

    /// Persists one storage buffer. Throws only when the archive itself cannot store anything.
    func ingest(_ bytes: Data, device: UUID) throws -> IngestResult {
        guard indexed else { throw KeeperArchiveError.notIndexed }
        guard canCapture else { throw KeeperArchiveError.unavailable(String(describing: archive.state)) }
        let index: UInt32
        do { index = try FlashPage.trialIndex(of: bytes) }
        catch {
            let candidate = FlashPage.trialIndexCandidates(of: bytes).first
            try archive.preserveUnverifiedCapture(bytes, index: candidate ?? 0, conflictingReplay: false)
            return .unverified(candidate)
        }
        let session: UInt32
        do { session = try FlashPage.trialSession(of: bytes) }
        catch {
            try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: false)
            return .unverified(index)
        }
        let key = Key(device: device.uuidString, session: session, index: index)
        let hash = Self.hash(bytes)
        if let existing = known[key] {
            if existing == hash { return .replay(index) }
            try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: true)
            return .conflict(index)
        }
        let scope = try PageScope(device: key.device, session: session, epoch: Self.epoch)
        try archive.capture(storageBuffer: bytes, scope: scope, index: index, day: day(for: bytes))
        known[key] = hash
        return .stored(index)
    }

    /// Day folder from the page's own timestamp when plausible, else today's date.
    /// UNVERIFIED: that the Pendant timestamp is Unix milliseconds on every firmware.
    private func day(for bytes: Data) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        let current = now()
        if let ms = FlashPage.trialPage(storageBuffer: bytes).timestampMilliseconds {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            if date > Date(timeIntervalSince1970: 1_577_836_800), date < current.addingTimeInterval(2 * 86_400) {
                return formatter.string(from: date)
            }
        }
        return formatter.string(from: current)
    }

    static func hash(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func summary() -> ArchiveSummary {
        var result = ArchiveSummary()
        result.state = String(describing: archive.state)
        result.unverifiedFiles = Self.pageCount(in: root.appending(path: "unverified"))
        result.conflictFiles = Self.pageCount(in: root.appending(path: "conflicts"))
        result.quarantinedFiles = Self.pageCount(in: root.appending(path: "quarantine"))
        guard archive.state == .ready else { return result }
        var days: [String: Int] = [:]
        var sessions = Set<String>()
        do {
            try archive.forEachEntry { entry in
                result.pages += 1
                let parts = entry.rawPath.split(separator: "/")
                if parts.count == 4 { days[String(parts[1]), default: 0] += 1 }
                sessions.insert("\(entry.scope.device)/\(entry.scope.session)")
            }
        } catch { result.state = "unreadable (\(error))" }
        result.sessions = sessions.count
        result.days = days.keys.sorted().map { .init(day: $0, pages: days[$0] ?? 0) }
        return result
    }

    private static func pageCount(in folder: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".page") }.count
    }

    // MARK: Export

    struct ManifestFile: Codable, Equatable { let path: String; let sha256: String }
    struct Manifest: Codable { let files: [ManifestFile] }

    /// Copies verified raw pages, a consolidated ledger, evidence folders and manifests into
    /// Documents/Exports/<timestamp>/. The folder appears only after every page re-verifies.
    /// On a PC: `archive_verify.py scan <export> --out <report>` and
    /// `archive_verify.py check-copy <export>/export-manifest.json <export>`.
    func export(documents: URL, staging: URL, extra: [String: Data] = [:]) throws -> URL {
        guard archive.state == .ready else { throw KeeperArchiveError.unavailable(String(describing: archive.state)) }
        let files = FileManager.default
        let work = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: work) }
        var listed: [ManifestFile] = []
        var raw: [ManifestFile] = []
        var ledgerLines = Data()
        let lineEncoder = JSONEncoder()
        lineEncoder.outputFormatting = [.sortedKeys]
        var entries: [LedgerEntry] = []
        try archive.forEachEntry { entries.append($0) }
        guard !entries.isEmpty else { throw KeeperArchiveError.emptyArchive }
        entries.sort { ($0.rawPath, $0.index) < ($1.rawPath, $1.index) }
        for entry in entries {
            guard entry.rawPath.hasPrefix("raw/"), !entry.rawPath.contains("..") else {
                throw KeeperArchiveError.damagedPage(entry.rawPath)
            }
            let source = root.appending(path: entry.rawPath)
            let bytes = try Data(contentsOf: source)
            guard Self.hash(bytes) == entry.sha256 else { throw KeeperArchiveError.damagedPage(entry.rawPath) }
            let target = work.appending(path: entry.rawPath)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .withoutOverwriting)
            listed.append(.init(path: entry.rawPath, sha256: entry.sha256))
            raw.append(.init(path: String(entry.rawPath.dropFirst(4)), sha256: entry.sha256))
            ledgerLines.append(try lineEncoder.encode(entry))
            ledgerLines.append(0x0a)
        }
        try write(ledgerLines, "ledger/ledger.jsonl", in: work, listing: &listed)
        for folder in ["unverified", "conflicts", "quarantine"] {
            let source = root.appending(path: folder)
            for name in ((try? files.contentsOfDirectory(atPath: source.path)) ?? []).sorted() where name.hasSuffix(".page") {
                let bytes = try Data(contentsOf: source.appending(path: name))
                try write(bytes, "evidence/\(folder)/\(name)", in: work, listing: &listed)
            }
        }
        for (name, bytes) in extra.sorted(by: { $0.key < $1.key }) {
            try write(bytes, name, in: work, listing: &listed)
        }
        let encoder = JSONEncoder.keeper
        try write(encoder.encode(Manifest(files: raw.sorted { $0.path < $1.path })), "raw-manifest.json",
                  in: work, listing: &listed)
        try encoder.encode(Manifest(files: listed.sorted { $0.path < $1.path }))
            .write(to: work.appending(path: "export-manifest.json"), options: .withoutOverwriting)

        let exports = documents.appending(path: "Exports", directoryHint: .isDirectory)
        try files.createDirectory(at: exports, withIntermediateDirectories: true)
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
        try files.moveItem(at: work, to: destination)
        return destination
    }

    private func write(_ bytes: Data, _ path: String, in work: URL, listing: inout [ManifestFile]) throws {
        let target = work.appending(path: path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target, options: .withoutOverwriting)
        listing.append(.init(path: path, sha256: Self.hash(bytes)))
    }
}
